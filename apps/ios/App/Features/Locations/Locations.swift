import NetworkExtension
import SwiftUI

/// Root and the navigation stack keep their identities while tabs change.
/// Forward only the inputs consumed by the VPN screen. Other profile fields,
/// device lists and Geo progress cannot invalidate the catalogue.
private struct ConnectionDisplay: Equatable, Sendable {
    let policy: ConnectionPolicy
    let libraryRevision: UInt64
    let libraryPhase: Client.LibraryPhase
    let activeID: String?
    let started: Date?
    let issue: String?
    let error: String?
    let refreshing: UUID?
    let signedIn: Bool
    let expiry: String
    let changesBlocked: Bool
    let removalBlocked: Bool
    let canMeasureIdle: Bool

    @MainActor init(client: Client) {
        policy = client.policy(for: client.status)
        libraryRevision = client.libraryRevision
        libraryPhase = client.libraryPhase
        activeID = client.activeServerID
        started = client.started
        issue = client.vpnIssue
        error = client.vpnError
        refreshing = client.refreshingID
        signedIn = client.signedIn
        expiry = client.profile.expiry
        changesBlocked = client.locationChangesBlocked(for: policy)
        removalBlocked = changesBlocked || !client.canRemoveStoredProfiles
        canMeasureIdle = client.warning == nil && client.canMeasureIdle
    }
}

struct ConnectionScreen: View {
    @Environment(\.scenePhase) private var phase
    @ObservedObject var client: Client
    @Binding var tab: SectionTab
    @Binding var importSource: SubscriptionImportSource?
    @Binding var metricsVisible: Bool

    var body: some View {
        let visible = tab == .connection && phase != .background
        ConnectionContent(client: client, display: visible ? ConnectionDisplay(client: client) : nil,
                          tab: $tab, importSource: $importSource, metricsVisible: $metricsVisible)
            .equatable()
    }
}

private struct ConnectionContent: View, Equatable {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    let client: Client
    let display: ConnectionDisplay?

    // Bindings, environment and local State keep their own SwiftUI dependencies.
    // The parent always owns the same three binding locations.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.client === rhs.client && lhs.display == rhs.display
    }

    @Binding var tab: SectionTab
    @Binding var importSource: SubscriptionImportSource?
    @Binding var metricsVisible: Bool
    @AppStorage("locationsGrid") private var locationsGrid = true
    @AppStorage("dns") private var dns = DNSPolicy.defaultAddress
    @AppStorage("killSwitch") private var killSwitch = false
    @State private var inspectingServer: LocationRow?
    @State private var favoritesOnly = false
    @State private var gridColumns = 2
    @State private var managingLocations = false
    @State private var pendingRemoval: ManualRemoval?
    @StateObject private var latency = LocationLatency()

    private var probesAllowed: Bool {
        phase == .active && tab == .connection && importSource == nil &&
            inspectingServer == nil && !managingLocations && pendingRemoval == nil
    }

    private var idleContext: LibraryState.Revision? {
        guard probesAllowed, !testing, client.warning == nil, client.canMeasureIdle else { return nil }
        return client.library.revision
    }

    private var testing: Bool { latency.running }
    private var connected: Bool { client.status == .connected && client.vpnIssue == nil }
    private var cannotEditLocations: Bool { display?.changesBlocked ?? client.locationChangesBlocked }
    private var gridAvailable: Bool { gridColumns > 1 && dynamicTypeSize < .xxLarge }
    private var visibleError: String? {
        if let message = client.vpnError { return message }
        if client.vpnIssue != nil && client.inactive {
            return String(localized: "Можно импортировать и выбирать локации без VPN. Подробности в журнале VPN.")
        }
        return client.vpnIssue
    }

    var body: some View {
        let index = client.locationCatalogue(favoritesOnly: favoritesOnly)
        ScrollViewReader { reader in
            connectionList(reader, index: index)
        }
        // Keep the selected list stable while an import is being validated.
        .disabled(importSource?.isWorking == true && client.inactive)
        .navigationTitle("VPN")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { importSource = .clipboard } label: {
                        Label("Вставить из буфера", systemImage: "doc.on.clipboard")
                    }
                    .accessibilityIdentifier("import.clipboard")
                    Button { importSource = .qr } label: {
                        Label("Сканировать QR-код", systemImage: "qrcode.viewfinder")
                    }
                    .accessibilityIdentifier("import.qr")
                    Button { importSource = .file } label: {
                        Label("Выбрать файл", systemImage: "doc")
                    }
                    .accessibilityIdentifier("import.file")
                } label: {
                    if importSource?.isWorking == true {
                        ProgressView().accessibilityLabel("Добавление профиля…")
                    } else {
                        Label("Добавить подписку", systemImage: "plus")
                    }
                }
                .menuOrder(.fixed)
                .disabled(cannotEditLocations || importSource != nil)
                .accessibilityIdentifier("import.add")
            }
        }
        .navigationDestination(isPresented: $managingLocations) {
            ImportedLocations(client: client)
        }
        .sheet(item: $inspectingServer) { item in
            if let server = client.library.servers.first(where: { $0.id == item.id && $0.subscriptionID == nil }) {
                ServerInspectorSheet(server: server)
            }
        }
        .onChange(of: client.library.revision) { _ in
            latency.libraryChanged(client.locationCatalogue(favoritesOnly: false))
            pendingRemoval = nil
            if index.groups[nil] == nil { managingLocations = false }
            if let row = inspectingServer, !client.library.servers.contains(where: { $0.id == row.id && $0.subscriptionID == nil }) {
                inspectingServer = nil
            }
        }
        .onChange(of: display?.removalBlocked) { if $0 != false { pendingRemoval = nil } }
        .onChange(of: favoritesOnly && !index.hasFavorites) { empty in
            if empty { setFavoritesOnly(false) }
        }
        .task(id: idleContext, priority: .utility) {
            if idleContext != nil { await client.measureIdleIfNeeded() }
        }
        .onAppear { latency.setVisible(probesAllowed) }
        .onChange(of: probesAllowed) { latency.setVisible($0) }
        .onChange(of: client.status) { _ in latency.cancel() }
        .onDisappear { latency.setVisible(false) }
    }

    private func connectionList(_ reader: ScrollViewProxy, index: LocationCatalogue) -> some View {
        List {
            if !client.inactive || !client.vpnLoaded || (!index.allExpired && !client.library.servers.isEmpty) {
                Section {
                    ConnectionControl(client: client, policy: display?.policy ?? client.policy(for: client.status),
                                      index: index, metricsVisible: $metricsVisible,
                                      toggle: toggle, showServers: { showServers(reader) })
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                } footer: {
                    if let issue = visibleError {
                        Label(issue, systemImage: "exclamationmark.triangle")
                    }
                }
            }
            switch client.libraryPhase {
            case .loading:
                // The connection header already shows initial progress.
                if client.vpnLoaded { ProgressView().frame(maxWidth: .infinity) }
            case .unavailable:
                Section {
                    Label("Не удалось прочитать сохранённые профили", systemImage: "exclamationmark.triangle")
                    Button("Повторить") { client.retryLibrary() }
                        .disabled(client.busy || client.loginActive)
                }
            case .ready:
                if client.library.servers.isEmpty && client.library.subscriptions.isEmpty {
                    emptyLocationsSection
                } else {
                    catalogue(index)
                }
            }
        }
        .listStyle(.insetGrouped)
        .catalogueSpacing()
        .locationGridCapacity($gridColumns)
    }

    @ViewBuilder private func catalogue(_ index: LocationCatalogue) -> some View {
        let changesBlocked = cannotEditLocations
        let removalBlocked = display?.removalBlocked ?? client.locationRemovalBlocked
        let account = client.library.accountSubscription.map {
            SubscriptionDisplay($0, client: client, changesBlocked: changesBlocked, removalBlocked: removalBlocked)
        }
        let custom = client.library.subscriptions.compactMap { item in
            item.isCustom ? SubscriptionDisplay(item, client: client, changesBlocked: changesBlocked,
                                                 removalBlocked: removalBlocked) : nil
        }
        // Filtering can leave a manual group with no visible locations.
        let manual = index.groups[nil].flatMap { $0.sections.isEmpty && !$0.expired ? nil : $0 }
        catalogueHeader(account: account, index: index)
            .id("locations")

        if let account {
            SubscriptionCard(client: client, subscription: account, importSource: $importSource)
            locationSections(index.groups[account.id])
        }
        if !custom.isEmpty {
            if account != nil || manual != nil { listHeading("Другие подписки") }
            ForEach(custom) { item in
                SubscriptionCard(client: client, subscription: item, importSource: $importSource)
                locationSections(index.groups[item.id])
            }
        }
        if let manual {
            if !client.library.subscriptions.isEmpty { listHeading("Импортированные локации") }
            locationSections(manual)
        }
    }

    private func catalogueHeader(account: SubscriptionDisplay?, index: LocationCatalogue) -> some View {
        let layout = dynamicTypeSize >= .xxLarge
            ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 0))
            : AnyLayout(HStackLayout(spacing: 4))
        return layout {
            Text(favoritesOnly ? String(localized: "Избранные") : String(localized: "Локации"))
                .font(.title2.bold())
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 4) {
                if let account {
                    SubscriptionRefreshButton(client: client, subscription: account)
                        .disabled(importSource != nil)
                } else if client.signedIn && client.library.removedLocally == true {
                    Button {
                        client.run { try await client.restoreSubscription() }
                    } label: {
                        Image(systemName: "arrow.clockwise").font(.title3)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.borderless)
                    .disabled(importSource != nil || cannotEditLocations)
                    .accessibilityLabel("Загрузить подписку аккаунта")
                }
                locationsMenu(index: index)
            }
            .fixedSize()
        }
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets())
    }

    private func listHeading(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.title3.bold())
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }

    @ViewBuilder private func locationSections(_ group: LocationCatalogue.Group?) -> some View {
        if group?.expired == true {
            Section {
                Label("Подписка закончилась", systemImage: "clock.badge.exclamationmark")
                    .font(.headline)
                Button("Продлить в профиле") { tab = .account }
            }
        } else {
            ForEach(group?.sections ?? []) { section in
                Section {
                    LocationRows(
                        client: client, servers: section.servers,
                        gridColumns: locationsGrid && gridAvailable ? gridColumns : 1,
                        selectedID: client.library.selected, activeID: connected ? client.activeServerID : nil,
                        generation: client.library.generation, canSelect: display?.policy.canSelect ?? client.canSelectServer,
                        removalBlocked: display?.removalBlocked ?? client.locationRemovalBlocked, testing: testing,
                        reserveLatency: testing || latency.hasReadings, readings: latency.readings(for: section),
                        pendingRemoval: $pendingRemoval, inspectingServer: $inspectingServer,
                        select: selectServer, measure: { measure(only: $0) }
                    )
                } header: {
                    groupHeading(section)
                        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 6, trailing: 0))
                }
            }
        }
    }

    private func groupHeading(_ section: LocationSection) -> some View {
        HStack(spacing: 6) {
            if section.smart {
                Image(systemName: "sparkles")
                    .foregroundStyle(Color.drugLeaf)
                    .accessibilityHidden(true)
            }
            Text(verbatim: section.title)
                .font(.headline)
                .foregroundStyle(.primary)
            Text(section.servers.count.formatted())
                .font(.subheadline.monospacedDigit())
                .fixedSize()
                .foregroundStyle(.secondary)
        }
        .textCase(nil)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier(section.accessibilityID)
    }

    private func setFavoritesOnly(_ enabled: Bool) {
        guard enabled != favoritesOnly else { return }
        // Cancel before changing the set of rows, including automatic resets.
        latency.cancel()
        favoritesOnly = enabled
    }

    private func showServers(_ reader: ScrollViewProxy) {
        if favoritesOnly && client.current?.favorite != true { setFavoritesOnly(false) }
        withAnimation(reduceMotion ? nil : .default) {
            reader.scrollTo("locations", anchor: .top)
        }
    }

    private func toggle() {
        guard client.canToggleVPN else { return }
        latency.cancel()
        client.toggle(dns: dns, killSwitch: killSwitch)
    }

    private func selectServer(_ id: String) {
        guard client.canSelectServer else { return }
        latency.cancel()
        client.selectServer(id, dns: dns, killSwitch: killSwitch)
    }

    private func measure(only row: LocationRow? = nil) {
        guard probesAllowed else { return }
        latency.start(client: client, favoritesOnly: favoritesOnly, only: row)
    }

    private func locationsMenu(index: LocationCatalogue) -> some View {
        Menu {
            if gridAvailable {
                Picker("Вид", selection: $locationsGrid) {
                    Label("Список", systemImage: "list.bullet").tag(false)
                    Label("Сетка", systemImage: "square.grid.2x2").tag(true)
                }
                .pickerStyle(.inline)
            }
            if index.hasFavorites {
                Toggle(isOn: Binding(get: { favoritesOnly }, set: { setFavoritesOnly($0) })) {
                    Label("Только избранные", systemImage: favoritesOnly ? "star.fill" : "star")
                }
            }
            Button {
                if testing { latency.cancel() } else {
                    measure()
                }
            } label: {
                Label(testing ? "Остановить замер задержки" : "Измерить задержку",
                      systemImage: testing ? "stop.circle" : "speedometer")
            }
            .disabled(!testing && !index.canMeasure)
            if index.groups[nil] != nil {
                Button { managingLocations = true } label: {
                    Label("Импортированные локации", systemImage: "checklist")
                }
            }
        } label: {
            if testing {
                ProgressView().frame(minWidth: 44, minHeight: 44)
            } else {
                Image(systemName: "ellipsis.circle")
                    .font(.title3)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
        }
        .tint(.drugLeaf)
        .buttonStyle(.borderless)
        .accessibilityLabel("Управление локациями")
        .accessibilityIdentifier("locations.menu")
    }

    // MARK: - Empty State

    private var emptyLocationsSection: some View {
        Section {
            EmptyStateView(String(localized: "Нет добавленных локаций"), systemImage: "globe",
                           description: String(localized: "Нажмите «+», чтобы добавить ссылку, файл или QR-код.")) {
                if client.signedIn {
                    Button("Загрузить подписку аккаунта") {
                        client.run { try await client.restoreSubscription() }
                    }
                    .disabled(cannotEditLocations)
                } else {
                    Button("Войти в аккаунт") { tab = .account }
                }
            }
            .listRowBackground(Color.clear)
        } footer: {
            if let issue = visibleError, client.inactive, client.vpnLoaded {
                Label(issue, systemImage: "info.circle")
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

extension View {
    // Publish only a change in capacity, never the continuous window width.
    func locationGridCapacity(_ columns: Binding<Int>) -> some View {
        self.onGeometryChange(for: Int.self) { proxy in
            let sides = proxy.safeAreaInsets.leading + proxy.safeAreaInsets.trailing
            return LocationGridRows.columnCount(for: proxy.size.width - sides)
        } action: { count in
            if columns.wrappedValue != count { columns.wrappedValue = count }
        }
    }

    @ViewBuilder fileprivate func catalogueSpacing() -> some View {
        if #available(iOS 17, *) {
            listSectionSpacing(.compact)
        } else {
            self
        }
    }
}
