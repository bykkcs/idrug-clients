import NetworkExtension
import SwiftUI
import UIKit

extension Server {
    var family: String {
        kind.components(separatedBy: " · ").first ?? kind
    }

    var transportLabel: String {
        let parts = kind.components(separatedBy: " · ")
        return parts.count > 1 ? parts[1] : kind
    }

    private static func startsWithRegionalFlag(_ text: String) -> Bool {
        guard let first = text.unicodeScalars.first else { return false }
        return (0x1F1E6...0x1F1FF).contains(first.value)
    }

    private static let flags: [(String, String)] = [
        ("Лучший", "🇪🇺"), ("Европа", "🇪🇺"), ("Германия", "🇩🇪"), ("Берлин", "🇩🇪"), ("Франкфурт", "🇩🇪"),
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

    var flagEmoji: String {
        let cleaned = strippedName
        if Self.startsWithRegionalFlag(cleaned), let first = cleaned.first {
            return String(first)
        }
        for (keyword, flag) in Self.flags where cleaned.localizedCaseInsensitiveContains(keyword) {
            return flag
        }
        return isSmart ? "🧠" : "🌐"
    }

    private var strippedName: String {
        name
            .replacingOccurrences(of: "🍏", with: "")
            .replacingOccurrences(of: "🧠", with: "")
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    var displayNameWithoutFlag: String {
        let cleaned = strippedName
        if Self.startsWithRegionalFlag(cleaned), let first = cleaned.first {
            return cleaned.dropFirst(String(first).count).trimmingCharacters(in: .whitespaces)
        }
        return cleaned
    }

    var title: String {
        let plain = displayNameWithoutFlag
        let flag = flagEmoji
        if plain.isEmpty { return cleanedFallback }
        return "\(flag) \(plain)"
    }

    private var cleanedFallback: String {
        let s = strippedName
        return s.isEmpty ? name : s
    }

    var metadataDetail: String? {
        let t = transportLabel
        if t.isEmpty || t == family { return nil }
        if isSmart && t.caseInsensitiveCompare("Smart") == .orderedSame { return nil }
        return t
    }
}

private enum LocationFilter: Hashable {
    case all, smart, favorites
}

struct ConnectionScreen: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    @ObservedObject var client: Client
    @Binding var tab: SectionTab
    @Binding var importing: Bool
    @AppStorage("locationsGrid") private var locationsGrid = false
    @AppStorage("dns") private var dns = "1.1.1.1"
    @AppStorage("killSwitch") private var killSwitch = false
    @State private var scanningQR = false
    @State private var heroVisible = true
    @State private var inspectingServer: Server?
    @State private var filter = LocationFilter.all
    @State private var query = ""
    @State private var expanded = false
    @State private var deletionID: String?
    @State private var latency = [String: Int]()
    @State private var latencyTask: Task<Void, Never>?

    private var testing: Bool { latencyTask != nil }
    private var connected: Bool { client.status == .connected && client.vpnIssue == nil }
    private var cannotEditLocations: Bool { client.locationChangesBlocked }
    private var useGrid: Bool { locationsGrid && !dynamicTypeSize.isAccessibilitySize }
    private var expired: Bool { client.library.servers.isExpiryNotice }
    private var missingSelection: Bool { client.current == nil && !client.library.servers.isEmpty && !cannotEditLocations }
    private var waiting: Bool { !client.vpnLoaded || client.vpnBusy || client.status == .disconnecting }
    private var actionTitle: String {
        if waiting && client.vpnLoaded { return String(localized: "Подождите…") }
        if missingSelection && client.vpnLoaded { return String(localized: "Выбрать сервер") }
        return client.vpnActionTitle
    }

    var body: some View {
        ScrollViewReader { reader in
            List {
                if !expired || !client.inactive || !client.vpnLoaded {
                    Section {
                        connectionHero(reader)
                            .listRowBackground(Color.clear)
                            .listRowInsets(EdgeInsets())
                            .onAppear { heroVisible = true }
                            .onDisappear { heroVisible = false }
                    }
                }
                if let issue = client.vpnIssue ?? client.vpnError {
                    Section {
                        Label(issue, systemImage: "exclamationmark.triangle")
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                        if client.vpnIssue != nil {
                            Button("Проверить настройки") { tab = .settings }
                        }
                    }
                }
                if expired {
                    expiredSection
                } else if client.library.servers.isEmpty {
                    emptyLocationsSection
                } else {
                    if client.library.source != nil { subscriptionSection }
                    catalogue
                }
            }
            .listStyle(.insetGrouped)
            .scrollDismissesKeyboard(.interactively)
            .refreshable { await client.pullToRefresh() }
            .navigationTitle("Подключение")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if !heroVisible, !expired, client.current != nil {
                        Button { performAction(reader) } label: {
                            if waiting {
                                ProgressView()
                            } else {
                                Image(systemName: connected ? "power.circle.fill" : "power.circle")
                            }
                        }
                        .disabled(!client.canToggleVPN)
                        .accessibilityLabel(actionTitle)
                    }
                    if client.busy { ProgressView().accessibilityLabel("Обновление…") }
                    importMenu
                }
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic),
                    prompt: "Страна, город или протокол")
        .sheet(isPresented: $scanningQR) {
            LiveQRScannerSheet { scanned in
                scanningQR = false
                Task { @MainActor in
                    await client.restoreVPN()
                    guard !cannotEditLocations else {
                        client.warning = String(localized: "Импорт сейчас недоступен. Проверьте состояние VPN и повторите сканирование.")
                        return
                    }
                    client.run { try await client.install(scanned) }
                }
            }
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
                expanded = false
            }
            sanitizeActiveFilter()
        }
        .onChange(of: client.library.servers.map(\.favorite)) { _ in sanitizeActiveFilter() }
        .onChange(of: phase) { if $0 != .active { latencyTask?.cancel() } }
        .onDisappear { latencyTask?.cancel() }
    }

    private var expiredSection: some View {
        Section {
            Label("Подписка закончилась", systemImage: "clock.badge.exclamationmark")
                .font(.headline)
            Button("Продлить в профиле") { tab = .account }
            if client.library.source != nil {
                Button("Обновить после продления") { client.run { try await client.reload() } }
                    .disabled(cannotEditLocations)
            }
            RemoveLibraryButton(client: client)
        }
    }

    @ViewBuilder private var catalogue: some View {
        let list = filteredServers
        locationsControlBarSection(available: list.contains { !$0.wire })
        filterSection
        if list.isEmpty {
            Section {
                EmptyStateView(String(localized: "Нет совпадений"), systemImage: "magnifyingglass",
                               description: String(localized: "Попробуйте другое название или снимите фильтр.")) {
                    Button("Сбросить поиск") {
                        query = ""
                        filter = .all
                    }
                }
                .listRowBackground(Color.clear)
            }
        } else {
            let smart = list.filter(\.isSmart)
            let direct = Dictionary(grouping: list.filter { !$0.isSmart }, by: \.family)
            if !smart.isEmpty {
                Section {
                    serverGroup(smart)
                } header: {
                    Label("Умная маршрутизация", systemImage: "sparkles")
                }
            }
            ForEach(direct.keys.sorted(), id: \.self) { family in
                Section(family) { serverGroup(direct[family] ?? []) }
            }
        }
    }

    private func sanitizeActiveFilter() {
        if filter == .favorites && !client.library.servers.contains(where: \.favorite) {
            filter = .all
        } else if filter == .smart && !client.library.servers.contains(where: \.isSmart) {
            filter = .all
        }
    }

    private func showServers(_ reader: ScrollViewProxy) {
        withAnimation(reduceMotion ? nil : .default) {
            reader.scrollTo("locations", anchor: .top)
        }
    }

    private func performAction(_ reader: ScrollViewProxy) {
        guard client.canToggleVPN else { return }
        latencyTask?.cancel()
        if missingSelection {
            showServers(reader)
        } else if client.current == nil && !cannotEditLocations {
            importing = true
        } else {
            client.runVPN { try await client.toggle(dns: dns, killSwitch: killSwitch) }
        }
    }

    private var importMenu: some View {
        Menu {
            Button("Вставить из буфера", systemImage: "doc.on.clipboard") {
                let clip = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if clip.isEmpty {
                    client.warning = String(localized: "Буфер обмена пуст. Скопируйте ссылку подписки или конфиг.")
                } else {
                    client.run { try await client.install(clip) }
                }
            }
            Button("Сканировать QR", systemImage: "qrcode.viewfinder") {
                scanningQR = true
            }
            Button("Файл или вручную", systemImage: "doc.badge.plus") {
                importing = true
            }
            .accessibilityIdentifier("import.manual")
        } label: {
            Label("Добавить подписку", systemImage: "plus")
        }
        .disabled(cannotEditLocations)
        .accessibilityIdentifier("import.add")
        .accessibilityLabel("Добавить подписку")
    }

    private func locationsControlBarSection(available: Bool) -> some View {
        Section {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text("Локации")
                        .font(.title2.weight(.bold))
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 4)
                    locationControls(available: available)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Локации")
                        .font(.title2.weight(.bold))
                    HStack { Spacer(); locationControls(available: available) }
                }
            }
            .listRowBackground(Color.clear)
            .id("locations")
            .listRowInsets(EdgeInsets(top: 2, leading: 4, bottom: 2, trailing: 4))
        }
    }

    private func locationControls(available: Bool) -> some View {
        HStack(spacing: 2) {
            Button {
                if testing { latencyTask?.cancel() } else { measure(filteredServers) }
            } label: {
                Image(systemName: testing ? "stop.circle.fill" : "speedometer")
                    .font(.body.weight(.medium))
                    .foregroundStyle(testing ? Color.orange : Color.drugLeaf)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(!testing && !available)
            .accessibilityLabel(testing ? "Остановить замер задержки" : "Измерить задержку")

            Button {
                locationsGrid.toggle()
            } label: {
                Image(systemName: locationsGrid ? "list.bullet" : "square.grid.2x2")
                    .font(.body.weight(.medium))
                    .foregroundStyle(Color.primary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(dynamicTypeSize.isAccessibilitySize)
            .adaptiveSelectionHaptic(trigger: locationsGrid)
            .accessibilityLabel(locationsGrid ? "Переключить на список" : "Переключить на сетку")

            if client.library.source != nil {
                Button {
                    client.run { try await client.reload() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.body.weight(.medium))
                        .foregroundStyle(Color.drugLeaf)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(cannotEditLocations)
                .accessibilityLabel("Обновить подписку")
            }
        }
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

    private func connectionHero(_ reader: ScrollViewProxy) -> some View {
        VStack(spacing: 12) {
            Label(client.label, systemImage: connected ? "checkmark.shield.fill" : "shield")
                .font(.title2.bold())
                .foregroundStyle(connected ? Color.drugMint : Color.primary)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("vpn.state")

            Button { performAction(reader) } label: {
                ZStack {
                    if waiting {
                        ProgressView().controlSize(.large)
                    } else {
                        Image(systemName: client.vpnIssue != nil ? "arrow.clockwise" : client.current == nil && client.inactive ? "plus" : "power")
                            .font(.largeTitle.weight(.semibold))
                    }
                }
                .frame(minWidth: 96, minHeight: 96)
            }
            .connectionButtonStyle(connected: connected)
            .disabled(!client.canToggleVPN)
            .adaptiveImpactHaptic(trigger: connected)
            .accessibilityLabel(actionTitle)
            .accessibilityValue(client.label)
            .accessibilityIdentifier("vpn.power")

            Text(actionTitle)
                .font(.headline)
                .accessibilityHidden(true)
            if connected, let start = client.started {
                SessionMetrics(start: start, traffic: client.traffic)
            }
            if connected, let id = client.activeServerID,
               let active = client.library.servers.first(where: { $0.id == id }) {
                Text("Подключено через \(active.title)")
                    .font(.subheadline)
            }
            if !expired, let server = client.current {
                Button { showServers(reader) } label: {
                    VStack(spacing: 3) {
                        if !connected || client.activeServerID != server.id {
                            Text("Выбрано · \(server.title)").font(.body.weight(.medium))
                        }
                        Label("Сменить сервер", systemImage: "globe")
                            .font(.subheadline)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("vpn.servers")
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }

    // MARK: - Empty State & Subscription Usage

    private var emptyLocationsSection: some View {
        Section {
            VStack(spacing: 14) {
                VStack(spacing: 4) {
                    Text("Нет добавленных локаций")
                        .font(.headline)
                    Text("Войдите или добавьте подписку по ссылке, из файла или QR-кода. При первом подключении iOS запросит разрешение на создание профиля VPN.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                Button {
                    if client.signedIn {
                        client.run { try await client.restoreSubscription() }
                    } else {
                        tab = .account
                    }
                } label: {
                    Label(
                        client.signedIn ? "Загрузить подписку аккаунта" : "Войти в аккаунт",
                        systemImage: "person.crop.circle"
                    )
                    .frame(maxWidth: .infinity)
                }
                .contentSecondaryButton()
                .disabled(client.signedIn && cannotEditLocations)
            }
            .padding(.vertical, 10)
        } footer: {
            Text("При обновлении подписки приложение обращается к её поставщику. Передачу идентификатора устройства можно настроить в разделе «Конфиденциальность».")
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
            DisclosureGroup(isExpanded: $expanded) {
                if let date = usage?.until {
                    LabeledContent("Действует до", value: date.formatted(date: .abbreviated, time: .omitted))
                } else if client.library.official, !client.expiry.isEmpty {
                    LabeledContent("Действует до", value: subscriptionDate(client.expiry))
                }
                if let last = UserDefaults.standard.object(forKey: "lastRefresh") as? Date {
                    LabeledContent("Обновлено", value: last.formatted(date: .abbreviated, time: .shortened))
                }
                if let server = client.current {
                    NavigationLink("Выбранный профиль") { ServerDetails(server: server) }
                }
                Button("Обновить сейчас", systemImage: "arrow.clockwise") {
                    client.run { try await client.reload() }
                }
                .disabled(cannotEditLocations)
                RemoveLibraryButton(client: client)
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label(client.library.official ? "Подписка iDrug" : "Внешняя подписка", systemImage: "sparkles.rectangle.stack")
                            .font(.subheadline.weight(.semibold))
                            .symbolRenderingMode(.hierarchical)
                        Spacer()
                        Text("\(client.library.servers.count.formatted()) лок.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let used = usage?.used {
                        Text(usageText(used, total: usage?.total))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let total = usage?.total, total > 0 {
                            ProgressView(value: Double(min(used, total)), total: Double(total))
                                .tint(Color.drugLeaf)
                        }
                    }
                }
                .padding(.vertical, 3)
            }
        }
    }

    // MARK: - Filter & Location Sections (Grid & List)

    @ViewBuilder private var filterSection: some View {
        let hasSmart = client.library.servers.contains(where: \.isSmart)
        let hasFavorites = client.library.servers.contains(where: \.favorite)
        if hasSmart || hasFavorites {
            Section {
                Picker("Фильтр", selection: $filter) {
                    Text("Все").tag(LocationFilter.all)
                    if hasSmart {
                        Text("Smart").tag(LocationFilter.smart)
                    }
                    if hasFavorites || filter == .favorites {
                        Text("Избранные").tag(LocationFilter.favorites)
                    }
                }
                .adaptivePickerStyle(compact: dynamicTypeSize < .xxLarge)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
            }
        }
    }

    private var filteredServers: [Server] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return client.library.servers.filter { item in
            if filter == .smart && !item.isSmart { return false }
            if filter == .favorites && !item.favorite { return false }
            return term.isEmpty || item.name.localizedStandardContains(term)
                || item.kind.localizedStandardContains(term)
        }
    }

    @ViewBuilder private func serverGroup(_ servers: [Server]) -> some View {
        if useGrid {
            let columns = [GridItem(.adaptive(minimum: 152), spacing: 10)]
            LazyVGrid(columns: servers.count == 1 ? [GridItem(.flexible())] : columns, spacing: 10) {
                ForEach(servers) { item in
                    serverGridCard(item).modifier(removal(for: item))
                }
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
        } else {
            ForEach(servers) { item in
                serverRow(item).modifier(removal(for: item))
            }
        }
    }

    private func removal(for server: Server) -> ServerRemoval {
        ServerRemoval(client: client, id: server.id, title: server.title, deletionID: $deletionID)
    }

    private func serverGridCard(_ item: Server) -> some View {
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
                        if item.isSmart {
                            Image(systemName: "sparkles")
                                .font(.title2)
                                .foregroundStyle(Color.drugMint)
                                .accessibilityHidden(true)
                        } else {
                            Text(item.flagEmoji)
                                .font(.title2)
                                .accessibilityHidden(true)
                        }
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

                    Text(item.displayNameWithoutFlag.isEmpty ? item.title : item.displayNameWithoutFlag)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)

                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 4) {
                            Text(item.family)
                            Spacer(minLength: 2)
                            if let ms = latency[item.id] { latencyBadge(ms) }
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.family)
                            if let ms = latency[item.id] { latencyBadge(ms) }
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    if let detail = item.metadataDetail {
                        Text(detail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if selected || connectedHere {
                        Label(connectedHere ? "Подключено" : "Выбрано", systemImage: "checkmark.circle.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(accent)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, minHeight: 112, alignment: .topLeading)
                .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(!client.canSelectServer)
            .background(
                selected ? Color.drugLeaf.opacity(0.12) : Color(uiColor: .secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 18, style: .continuous)
            )
            .accessibilityAddTraits(selected ? .isSelected : [])
            .contextMenu { serverMenuButtons(item) }

            Menu {
                serverMenuButtons(item)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.body.weight(.medium))
                    .foregroundStyle(Color.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Действия для \(item.title)")
        }
    }

    private func serverRow(_ item: Server) -> some View {
        let selected = item.id == client.library.selected
        let connectedHere = connected && client.activeServerID == item.id
        let accent: Color = connectedHere ? .drugLime : .drugLeaf

        return Button {
            guard client.canSelectServer else { return }
            latencyTask?.cancel()
            client.selectServer(item.id, dns: dns, killSwitch: killSwitch)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if !dynamicTypeSize.isAccessibilitySize {
                    Text(item.flagEmoji).font(.title3).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.displayNameWithoutFlag.isEmpty ? item.title : item.displayNameWithoutFlag)
                        .font(.body.weight(selected ? .semibold : .regular))
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Text([item.isSmart ? "Smart" : nil, item.family, item.metadataDetail]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if selected || connectedHere {
                        Label(connectedHere ? "Подключено" : "Выбрано",
                              systemImage: connectedHere ? "checkmark.shield.fill" : "checkmark.circle.fill")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(accent)
                    }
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
        .listRowBackground(
            selected
                ? accent.opacity(connectedHere ? 0.16 : 0.11)
                : Color(uiColor: .secondarySystemGroupedBackground)
        )
        .accessibilityAddTraits(selected ? .isSelected : [])
        .disabled(!client.canSelectServer)
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                toggleFavorite(item)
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
            toggleFavorite(item)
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

    private func toggleFavorite(_ item: Server) {
        client.edit { state in
            if let index = state.servers.firstIndex(where: { $0.id == item.id }) {
                state.servers[index].favorite.toggle()
            }
        }
    }

    @ViewBuilder private func latencyBadge(_ ms: Int) -> some View {
        let color: Color = ms < 0 ? .secondary : ms < 120 ? .drugMint : ms < 260 ? .orange : .red
        Text(ms < 0 ? "—" : String(localized: "\(ms.formatted()) мс"))
            .font(.caption2.monospacedDigit().weight(.semibold))
            .foregroundStyle(color)
            .accessibilityLabel(ms < 0 ? Text("Нет ответа TCP") : Text("Задержка \(ms.formatted()) мс"))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(color.opacity(0.13), in: Capsule())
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
                if let transport = server.metadataDetail {
                    LabeledContent("Транспорт", value: transport)
                }
                LabeledContent("Режим", value: server.isSmart ? String(localized: "Smart-маршрутизация") : String(localized: "Прямой туннель"))
                LabeledContent("Размер профиля", value: String(localized: "\(max(1, server.config.count / 1024).formatted()) КиБ"))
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
