import NetworkExtension
import SwiftUI
import UIKit

extension Server {
    private static let flags: [(String, String)] = [
        ("Европа", "🇪🇺"), ("Германия", "🇩🇪"), ("Берлин", "🇩🇪"), ("Франкфурт", "🇩🇪"),
        ("Germany", "🇩🇪"), ("Нидерланды", "🇳🇱"), ("Амстердам", "🇳🇱"), ("Netherlands", "🇳🇱"),
        ("Финляндия", "🇫🇮"), ("Хельсинки", "🇫🇮"), ("Finland", "🇫🇮"),
        ("Швейцария", "🇨🇭"), ("Цюрих", "🇨🇭"), ("Switzerland", "🇨🇭"),
        ("Норвегия", "🇳🇴"), ("Осло", "🇳🇴"), ("Norway", "🇳🇴"),
        ("Великобритания", "🇬🇧"), ("Лондон", "🇬🇧"), ("United Kingdom", "🇬🇧"), ("London", "🇬🇧"),
        ("Болгария", "🇧🇬"), ("София", "🇧🇬"), ("Bulgaria", "🇧🇬"),
        ("Польша", "🇵🇱"), ("Варшава", "🇵🇱"), ("Poland", "🇵🇱"),
        ("Чехия", "🇨🇿"), ("Прага", "🇨🇿"), ("Czech", "🇨🇿"),
        ("Испания", "🇪🇸"), ("Мадрид", "🇪🇸"), ("Spain", "🇪🇸"),
        ("Франция", "🇫🇷"), ("Париж", "🇫🇷"), ("France", "🇫🇷"),
        ("Швеция", "🇸🇪"), ("Стокгольм", "🇸🇪"), ("Sweden", "🇸🇪"),
        ("Австрия", "🇦🇹"), ("Вена", "🇦🇹"), ("Austria", "🇦🇹"),
        ("Италия", "🇮🇹"), ("Милан", "🇮🇹"), ("Italy", "🇮🇹"),
        ("Латвия", "🇱🇻"), ("Эстония", "🇪🇪"),
        ("Россия", "🇷🇺"), ("Москва", "🇷🇺"), ("Russia", "🇷🇺"),
        ("Турция", "🇹🇷"), ("Стамбул", "🇹🇷"), ("Turkey", "🇹🇷"),
        ("США", "🇺🇸"), ("USA", "🇺🇸"), ("Канада", "🇨🇦"),
        ("Япония", "🇯🇵"), ("Сингапур", "🇸🇬"), ("Казахстан", "🇰🇿")
    ]

    var displayName: ServerDisplayName {
        ServerDisplayName(name) {
            Self.flags.first { name.localizedCaseInsensitiveContains($0.0) }?.1 ?? (locationKind == .auto ? "🔀" : locationKind == .smart ? "🧠" : "🌐")
        }
    }

    var title: String { displayName.title }

    var protocolSummary: String {
        if let transport { return "\(family) · \(transport)" }
        return family
    }
}

struct ConnectionScreen: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    @ObservedObject var client: Client
    @Binding var tab: SectionTab
    @Binding var importSource: SubscriptionImportSource?
    @Binding var metricsVisible: Bool
    @AppStorage("locationsGrid") private var locationsGrid = true
    @AppStorage("dns") private var dns = "1.1.1.1"
    @AppStorage("killSwitch") private var killSwitch = false
    @State private var inspectingServer: Server?
    @ScaledMetric(relativeTo: .title) private var powerSize: CGFloat = 96
    @State private var favoritesOnly = false
    @State private var query = ""
    @State private var managingLocations = false
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var deletionID: String?
    @State private var latency = [String: Int]()
    @State private var latencyTask: Task<Void, Never>?

    private struct IdleContext: Equatable {
        let generation: UUID?
    }

    private var idleContext: IdleContext? {
        guard phase == .active, tab == .connection, importSource == nil, !testing, query.isEmpty,
              inspectingServer == nil, !managingLocations, deletionID == nil,
              client.warning == nil, client.canMeasureIdle else { return nil }
        return IdleContext(generation: client.library.generation)
    }

    private var testing: Bool { latencyTask != nil }
    private var connected: Bool { client.status == .connected && client.vpnIssue == nil }
    private var cannotEditLocations: Bool { client.locationChangesBlocked }
    private var useGrid: Bool { locationsGrid && dynamicTypeSize < .xxLarge }
    private var expired: Bool { client.library.servers.isExpiryNotice }
    private var missingSelection: Bool { client.current == nil && !client.library.servers.isEmpty && !cannotEditLocations }
    private var waiting: Bool { !client.vpnLoaded || client.vpnBusy }
    private var checking: Bool {
        !client.canStopSession && (client.vpnIssue != nil || client.status == .disconnecting)
    }
    private var visibleError: String? {
        if let message = client.vpnError { return message }
        if client.vpnIssue != nil && client.inactive {
            return String(localized: "Можно импортировать и выбирать локации без VPN. Подробности в журнале VPN.")
        }
        return client.vpnIssue
    }
    private var actionTitle: String {
        if waiting && client.vpnLoaded { return String(localized: "Подождите…") }
        if missingSelection && !checking && !client.canStopSession { return String(localized: "Выбрать сервер") }
        return client.vpnActionTitle
    }

    var body: some View {
        ScrollViewReader { reader in
            if !expired && !client.library.servers.isEmpty {
                connectionList(reader)
                    .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic),
                                prompt: "Страна, город или протокол")
            } else {
                connectionList(reader)
            }
        }
        // While a file is being read, keep the old selection stable until the importer
        // has checked whether replacing the current subscription needs confirmation.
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
        .sheet(item: $inspectingServer) { server in
            ServerInspectorSheet(server: server)
        }
        .onChange(of: client.library.servers.map(\.id)) { ids in
            latencyTask?.cancel()
            deletionID = nil
            let existing = Set(ids)
            latency = latency.filter { existing.contains($0.key) }
            if ids.isEmpty {
                query = ""
                managingLocations = false
            }
        }
        .onChange(of: client.library.servers.contains(where: \.favorite)) { hasFavorites in
            if !hasFavorites { favoritesOnly = false }
        }
        .task(id: idleContext, priority: .utility) {
            if idleContext != nil { await client.measureIdleIfNeeded() }
        }
        .onChange(of: phase) { if $0 != .active { latencyTask?.cancel() } }
        .onDisappear { latencyTask?.cancel() }
    }

    private func connectionList(_ reader: ScrollViewProxy) -> some View {
        List {
            if !query.isEmpty && client.canStopSession {
                Button { performAction(reader) } label: {
                    Label(actionTitle, systemImage: "stop.fill")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .tint(connected ? Color.drugMint : Color.secondary)
                .disabled(!client.canToggleVPN)
                .accessibilityValue(client.label)
                .accessibilityIdentifier("vpn.search.stop")
            }
            if !query.isEmpty, !expired, let issue = visibleError {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .font(.callout)
            }
            if query.isEmpty || expired || client.library.servers.isEmpty {
                if !client.inactive || !client.vpnLoaded || (!expired && !client.library.servers.isEmpty) {
                    Section {
                        connectionHero(reader)
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    } footer: {
                        if let issue = visibleError {
                            Label(issue, systemImage: "exclamationmark.triangle")
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                if expired {
                    Section {
                        Label("Подписка закончилась", systemImage: "clock.badge.exclamationmark")
                            .font(.headline)
                        Button("Продлить в профиле") { tab = .account }
                        if client.library.source != nil { SubscriptionRefreshButton(client: client) }
                        RemoveLibraryButton(client: client)
                    }
                } else if client.library.servers.isEmpty {
                    emptyLocationsSection
                } else if client.library.source != nil {
                    subscriptionSection
                }
            }
            if !expired && !client.library.servers.isEmpty {
                catalogue
            }
        }
        .listStyle(.insetGrouped)
        .scrollDismissesKeyboard(.interactively)
    }

    @ViewBuilder private var catalogue: some View {
        let sections = LocationSection.catalogue(client.library.servers, favoritesOnly: favoritesOnly, query: query)
        Section {
            if let first = sections.first {
                serverGroup(first.servers)
            } else {
                EmptyStateView(String(localized: "Нет совпадений"), systemImage: "magnifyingglass",
                               description: String(localized: "Попробуйте другое название или снимите фильтр.")) {
                    Button("Сбросить поиск") {
                        query = ""
                        favoritesOnly = false
                    }
                }
                .listRowBackground(Color.clear)
            }
        } header: {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(favoritesOnly ? String(localized: "Избранные") : String(localized: "Локации"))
                        .font(.title2.bold())
                        .foregroundStyle(.primary)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 4)
                    locationsMenu(sections)
                }
                if let first = sections.first { groupHeading(first) }
            }
            .textCase(nil)
            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 6, trailing: 0))
        }
        .id("locations")

        ForEach(sections.dropFirst()) { section in
            Section {
                serverGroup(section.servers)
            } header: {
                groupHeading(section)
                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 6, trailing: 0))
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
                .foregroundStyle(.secondary)
        }
        .textCase(nil)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("locations.section.\(section.id)")
    }

    private func showServers(_ reader: ScrollViewProxy) {
        if favoritesOnly && client.current?.favorite != true { favoritesOnly = false }
        withAnimation(reduceMotion ? nil : .default) {
            reader.scrollTo("locations", anchor: .top)
        }
    }

    private func performAction(_ reader: ScrollViewProxy) {
        guard client.canToggleVPN else { return }
        latencyTask?.cancel()
        if missingSelection && !checking && !client.canStopSession {
            showServers(reader)
        } else {
            client.toggle(dns: dns, killSwitch: killSwitch)
        }
    }

    private func locationsMenu(_ sections: [LocationSection]) -> some View {
        Menu {
            if dynamicTypeSize < .xxLarge {
                Picker("Вид", selection: $locationsGrid) {
                    Label("Список", systemImage: "list.bullet").tag(false)
                    Label("Сетка", systemImage: "square.grid.2x2").tag(true)
                }
                .pickerStyle(.inline)
            }
            if client.library.servers.contains(where: \.favorite) {
                Toggle("Только избранные", isOn: $favoritesOnly)
            }
            Button {
                if testing { latencyTask?.cancel() } else { measure(sections.flatMap(\.servers)) }
            } label: {
                Label(testing ? "Остановить замер задержки" : "Измерить задержку",
                      systemImage: testing ? "stop.circle" : "speedometer")
            }
            .disabled(!testing && !sections.contains { $0.servers.contains { !$0.wire } })
            if !client.library.official {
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
        .accessibilityLabel("Управление локациями")
        .accessibilityIdentifier("locations.menu")
        .adaptiveSelectionHaptic(trigger: useGrid)
    }

    // MARK: - Parallel Latency Measurement

    private func measure(_ servers: [Server]) {
        guard !testing else { return }
        let targets = servers.filter { !$0.wire }
        guard !targets.isEmpty else { return }
        latencyTask = Task {
            defer {
                latencyTask = nil
            }
            let maxConcurrency = 5
            var iterator = targets.makeIterator()
            var results = [String: Int]()
            var lastUpdate = ContinuousClock.now
            await withTaskGroup(of: (String, Int).self) { group in
                for _ in 0..<maxConcurrency {
                    if let next = iterator.next() {
                        group.addTask {
                            let ms = (try? await next.measure()) ?? -1
                            return (next.id, ms)
                        }
                    }
                }
                while let (id, ms) = await group.next() {
                    if Task.isCancelled {
                        group.cancelAll()
                        break
                    }
                    results[id] = ms
                    // One state change per batch keeps fast TCP results from rebuilding the list for every row.
                    if lastUpdate.duration(to: .now) >= .milliseconds(150) {
                        latency.merge(results) { _, new in new }
                        results.removeAll(keepingCapacity: true)
                        lastUpdate = .now
                    }
                    if !Task.isCancelled, let next = iterator.next() {
                        group.addTask {
                            let nextMs = (try? await next.measure()) ?? -1
                            return (next.id, nextMs)
                        }
                    }
                }
            }
            if !Task.isCancelled, !results.isEmpty {
                latency.merge(results) { _, new in new }
            }
        }
    }

    // MARK: - System-styled connection control
    // Status and statistics are content. Only the interactive circular button
    // receives the system's Liquid Glass button style on iOS 26.

    private var powerSymbol: String {
        if client.canStopSession { return "stop.fill" }
        if checking { return "arrow.clockwise" }
        return missingSelection ? "list.bullet" : "power"
    }

    private func connectionHero(_ reader: ScrollViewProxy) -> some View {
        let compact = verticalSizeClass == .compact
        let diameter = compact ? 76 : min(max(powerSize, 88), 112)
        let state = client.label
        return VStack(spacing: compact ? 8 : 12) {
            Label(state, systemImage: connected ? "checkmark.shield.fill" : "shield")
                .font(.headline)
                .foregroundStyle(connected ? Color.drugMint : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("vpn.state")

            Button { performAction(reader) } label: {
                ZStack {
                    if waiting {
                        ProgressView().controlSize(.large)
                    } else {
                        Image(systemName: powerSymbol)
                            .font(.largeTitle.weight(.semibold))
                            .imageScale(.large)
                    }
                }
                .frame(minWidth: diameter, minHeight: diameter)
                .contentShape(Circle())
            }
            .connectionButtonStyle(connected: connected)
            .disabled(!client.canToggleVPN)
            .adaptiveImpactHaptic(trigger: connected)
            .accessibilityLabel(actionTitle)
            .accessibilityValue(state)
            .accessibilityIdentifier("vpn.power")

            VStack(spacing: 0) {
                Text(actionTitle)
                    .font(.title3.weight(.semibold))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                    .onTapGesture { performAction(reader) }
                    .accessibilityHidden(true)
                if connected, let id = client.activeServerID, id != client.current?.id,
                   let active = client.library.servers.first(where: { $0.id == id }) {
                    Text("Подключено через \(active.title)").font(.subheadline)
                }
                if !expired, let server = client.current {
                    Button { showServers(reader) } label: {
                        HStack(spacing: 6) {
                            if connected && client.activeServerID == server.id {
                                Text("Подключено через \(server.title)")
                            } else {
                                Text(verbatim: server.title)
                            }
                            Image(systemName: "chevron.down")
                                .font(.caption.weight(.semibold))
                                .accessibilityHidden(true)
                        }
                        .font(.body.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityValue(connected && client.activeServerID == server.id ? Text("Подключено") : Text("Выбрано"))
                    .accessibilityHint("Сменить сервер")
                    .accessibilityIdentifier("vpn.servers")
                }
            }

            if connected, let start = client.started {
                SessionMetrics(start: start, traffic: client.traffic)
                    .onAppear { metricsVisible = true }
                    .onDisappear { metricsVisible = false }
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.top, compact ? 0 : 6)
    }

    // MARK: - Empty State & Subscription Usage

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

    private func usageText(_ used: Int64, total: Int64?) -> String {
        let transferred = Usage.displayBytes(used)
        if let total {
            return String(localized: "\(transferred) из \(Usage.displayBytes(total))")
        }
        return String(localized: "\(transferred) · без лимита")
    }

    private var subscriptionSection: some View {
        let usage = client.library.usage
        return Section {
            NavigationLink {
                SubscriptionDetails(client: client)
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(client.library.official ? String(localized: "Подписка iDrug") : String(localized: "Внешняя подписка"))
                            .font(.body.weight(.medium))
                        if client.busy { ProgressView() }
                    }
                    if let used = usage?.used {
                        Text(usageText(used, total: usage?.total))
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(.secondary)
                        if let total = usage?.total, total > 0 {
                            ProgressView(value: Double(min(used, total)), total: Double(total))
                                .tint(Color.drugLeaf)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            .accessibilityIdentifier("subscription.details")
        }
    }

    // MARK: - Location sections

    @ViewBuilder private func serverGroup(_ servers: [Server]) -> some View {
        if useGrid {
            // Give List a separate, reusable row per group of tiles. The last row
            // keeps empty columns so a lone entry has the same width as the rest.
            let columns = verticalSizeClass == .compact ? 3 : 2
            let starts = stride(from: 0, to: servers.count, by: columns).map { (index: $0, id: servers[$0].id) }
            ForEach(starts, id: \.id) { row in
                HStack(spacing: 10) {
                    ForEach(0..<columns, id: \.self) { column in
                        let index = row.index + column
                        if index < servers.count {
                            let item = servers[index]
                            let display = item.displayName
                            serverGridCard(item, display: display)
                                .modifier(removal(for: item, title: display.title))
                                .id(item.id)
                                .frame(minWidth: 0, maxWidth: .infinity)
                        } else {
                            Color.clear.frame(minWidth: 0, maxWidth: .infinity)
                        }
                    }
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 5, leading: 0, bottom: 5, trailing: 0))
            }
        } else {
            ForEach(servers) { item in
                let display = item.displayName
                serverRow(item, display: display).modifier(removal(for: item, title: display.title))
            }
        }
    }

    private func removal(for server: Server, title: String) -> ServerRemoval {
        ServerRemoval(client: client, id: server.id, title: title, deletionID: $deletionID)
    }

    private func locationBackground(selected: Bool, active: Bool) -> Color {
        if selected {
            return Color.drugLeaf.opacity(active ? 0.21 : 0.14)
        }
        return Color(uiColor: .secondarySystemGroupedBackground)
    }

    private func serverGridCard(_ item: Server, display: ServerDisplayName) -> some View {
        let selected = item.id == client.library.selected
        let connectedHere = connected && client.activeServerID == item.id
        let accent = connectedHere ? Color.drugLime : Color.drugLeaf

        return ZStack(alignment: .topTrailing) {
            Button {
                guard client.canSelectServer else { return }
                latencyTask?.cancel()
                client.selectServer(item.id, dns: dns, killSwitch: killSwitch)
            } label: {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Text(display.icon).font(.title2)
                        if item.favorite {
                            Image(systemName: "star.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .accessibilityLabel("Избранное")
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: 30)
                    .padding(.trailing, 44)

                    Text(display.body.isEmpty ? item.family : display.body)
                        .font(.subheadline.weight(.semibold))
                        .multilineTextAlignment(.leading)
                        .lineLimit(2, reservesSpace: true)
                        .fixedSize(horizontal: false, vertical: true)
                    VStack(alignment: .leading, spacing: 3) {
                        let summary = item.protocolSummary
                        ViewThatFits(in: .horizontal) {
                            Text(verbatim: summary).fixedSize(horizontal: true, vertical: false)
                            Text(verbatim: item.family)
                        }
                        .accessibilityLabel(Text(verbatim: summary))
                        .foregroundStyle(.secondary)
                        // Reserve the same row for every tile once the user measures latency.
                        if testing || !latency.isEmpty {
                            if let ms = latency[item.id] {
                                latencyBadge(ms)
                            } else {
                                Text("—").hidden()
                            }
                        }
                    }
                    .font(.caption)
                    .lineLimit(1)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(!client.canSelectServer)
            .background(
                locationBackground(selected: selected, active: connectedHere),
                in: RoundedRectangle(cornerRadius: 18, style: .continuous)
            )
            .overlay {
                if selected && differentiateWithoutColor {
                    RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(accent, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityValue(connectedHere ? Text("Подключено") : Text(""))

            Menu {
                serverMenuButtons(item)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.body.weight(.medium))
                    .foregroundStyle(Color.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Действия для \(display.title)")
        }
    }

    private func serverRow(_ item: Server, display: ServerDisplayName) -> some View {
        let selected = item.id == client.library.selected
        let connectedHere = connected && client.activeServerID == item.id

        return Button {
            guard client.canSelectServer else { return }
            latencyTask?.cancel()
            client.selectServer(item.id, dns: dns, killSwitch: killSwitch)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if !dynamicTypeSize.isAccessibilitySize {
                    Text(display.icon).font(.title3)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(dynamicTypeSize.isAccessibilitySize ? display.title : display.body.isEmpty ? item.family : display.body)
                        .font(.body.weight(selected ? .semibold : .regular))
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: item.protocolSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if dynamicTypeSize.isAccessibilitySize, let ms = latency[item.id] {
                        latencyBadge(ms)
                    }
                }
                Spacer(minLength: 0)
                if item.favorite {
                    Image(systemName: "star.fill")
                        .foregroundStyle(.orange)
                        .font(.caption)
                        .accessibilityLabel("Избранное")
                }
                if !dynamicTypeSize.isAccessibilitySize, let ms = latency[item.id] {
                    latencyBadge(ms)
                }
            }
            .padding(.vertical, 3)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(locationBackground(selected: selected, active: connectedHere))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue(connectedHere ? Text("Подключено") : Text(""))
        .disabled(!client.canSelectServer)
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                client.toggleFavorite(item.id)
            } label: {
                Label(item.favorite ? "Убрать" : "Избранное", systemImage: item.favorite ? "star.slash" : "star.fill")
            }
            .tint(.yellow)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                deletionID = item.id
            } label: {
                Label("Удалить", systemImage: "trash")
            }
            .disabled(client.locationRemovalBlocked)

            Button {
                measure([item])
            } label: {
                Label("Пинг", systemImage: "speedometer")
            }
            .tint(.drugLeaf)
            .disabled(testing || item.wire)
        }
        .contextMenu {
            serverMenuButtons(item)
        }
    }

    @ViewBuilder private func serverMenuButtons(_ item: Server) -> some View {
        Button {
            client.toggleFavorite(item.id)
        } label: {
            Label(item.favorite ? "Убрать из избранного" : "Добавить в избранное", systemImage: item.favorite ? "star.slash" : "star")
        }

        Button {
            measure([item])
        } label: {
            Label("Проверить задержку", systemImage: "speedometer")
        }
        .disabled(testing || item.wire)

        Button {
            inspectingServer = item
        } label: {
            Label("Параметры профиля", systemImage: "doc.text.magnifyingglass")
        }

        Divider()

        Button(role: .destructive) {
            deletionID = item.id
        } label: {
            Label("Удалить локацию", systemImage: "trash")
        }
        .disabled(client.locationRemovalBlocked)
    }

    @ViewBuilder private func latencyBadge(_ ms: Int) -> some View {
        let color: Color = ms < 0 ? .secondary : ms < 120 ? .drugMint : ms < 260 ? .orange : .red
        Text(ms < 0 ? "—" : String(localized: "\(ms.formatted()) мс"))
            .font(.caption.monospacedDigit().weight(.semibold))
            .foregroundStyle(color)
            .lineLimit(1)
            .accessibilityLabel(ms < 0 ? Text("Нет ответа TCP") : Text("Задержка \(ms.formatted()) мс"))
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
                Label("Обновить подписку", systemImage: "arrow.clockwise")
            }
        }
        .disabled(client.locationChangesBlocked || client.library.source == nil)
        .accessibilityIdentifier("subscription.refresh")
    }
}

private struct SubscriptionDetails: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var client: Client

    var body: some View {
        Form {
            Section {
                LabeledContent("Локации", value: client.library.servers.count.formatted())
                if let date = client.library.usage?.until {
                    LabeledContent("Действует до", value: date.formatted(date: .abbreviated, time: .omitted))
                } else if client.library.official, !client.expiry.isEmpty {
                    LabeledContent("Действует до", value: subscriptionDate(client.expiry))
                }
                if let last = UserDefaults.standard.object(forKey: "lastRefresh") as? Date {
                    LabeledContent("Обновлено", value: last.formatted(date: .abbreviated, time: .shortened))
                }
            }
            Section {
                SubscriptionRefreshButton(client: client)
            } footer: {
                if !client.inactive {
                    Text("Для обновления подписки отключите VPN.")
                }
            }
            Section {
                RemoveLibraryButton(client: client)
            }
        }
        .onChange(of: client.library.source) { if $0 == nil { dismiss() } }
        .navigationTitle(client.library.official ? String(localized: "Подписка iDrug") : String(localized: "Внешняя подписка"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ServerRemoval: ViewModifier {
    let client: Client
    let id: String
    let title: String
    @Binding var deletionID: String?

    func body(content: Content) -> some View {
        content.confirmationDialog(
            "Удалить «\(title)»?",
            isPresented: Binding(
                get: { deletionID == id },
                set: { if !$0 && deletionID == id { deletionID = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Удалить", role: .destructive) {
                guard !client.locationRemovalBlocked, client.library.servers.contains(where: { $0.id == id }) else { return }
                if client.library.servers.count == 1 {
                    client.run { try await client.removeAllLocations() }
                } else {
                    client.edit { lib in
                        lib.servers.removeAll { $0.id == id }
                        if lib.selected == id { lib.selected = lib.servers.first?.id ?? "" }
                    }
                }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            if client.library.servers.count == 1 {
                Text("Это последняя локация. Ссылка подписки и профиль VPN также будут удалены с iPhone.")
            } else {
                Text("Локация будет удалена с iPhone. При обновлении подписки она может вернуться.")
            }
        }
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

struct ServerInspectorSheet: View {
    let server: Server
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ServerDetails(server: server)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Готово") { dismiss() }
                    }
                }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

private struct ServerDetails: View {
    let server: Server

    var body: some View {
        List {
            Section("Основное") {
                LabeledContent("Название", value: server.title)
                LabeledContent("Протокол", value: server.family)
                if let transport = server.transport {
                    LabeledContent("Транспорт", value: transport)
                }
                LabeledContent("Раздел", value: server.locationKind.inSmartSection ? "Smart" : String(localized: "Обычные"))
                LabeledContent("Режим", value: server.isSmart ? String(localized: "Smart-маршрутизация") : String(localized: "Прямой туннель"))
                LabeledContent("Размер профиля", value: String(localized: "\(max(1, server.configSize / 1024).formatted()) КиБ"))
            }
            Section {
                Text("Секретные ключи, UUID и пароли скрыты из предпросмотра для безопасности.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .privacySensitive()
        .navigationTitle("Параметры профиля")
        .navigationBarTitleDisplayMode(.inline)
    }
}
