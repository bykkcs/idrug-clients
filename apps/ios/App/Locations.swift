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

    var flagEmoji: String {
        let cleaned = strippedName
        if Self.startsWithRegionalFlag(cleaned), let first = cleaned.first {
            return String(first)
        }
        let flags: [(String, String)] = [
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
        for (keyword, flag) in flags where cleaned.localizedCaseInsensitiveContains(keyword) {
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

extension Root {
    var home: some View {
        ZStack(alignment: .bottomTrailing) {
            homeScrollContent
            if !client.library.servers.isEmpty || !importing {
                floatingImportFAB
            }
        }
        .navigationTitle("iDrug")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("Добавить", systemImage: "plus") {
                    fabExpanded = false
                    importing = true
                }
                .disabled(cannotEditLocations)
                .accessibilityIdentifier("import.add")
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !heroVisible, client.current != nil {
                    compactToolbarConnectButton
                }
                supportToolbarButton
                if client.busy {
                    ProgressView()
                } else {
                    locationsMenu
                }
            }
        }
        .sheet(isPresented: $scanningQR) {
            LiveQRScannerSheet { scanned in
                scanningQR = false
                raw = scanned
                importing = true
            }
        }
        .sheet(item: $inspectingServer) { server in
            ServerInspectorSheet(server: server)
        }
        .onChange(of: client.library.servers.map(\.id)) { _, ids in
            let existing = Set(ids)
            latency = latency.filter { existing.contains($0.key) }
            sanitizeActiveFilter()
        }
        .onChange(of: client.library.servers.map(\.favorite)) { _, _ in
            sanitizeActiveFilter()
        }
    }

    @ViewBuilder private var homeScrollContent: some View {
        let list = List {
            Section {
                connectionHero
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                    .onAppear { heroVisible = true }
                    .onDisappear { heroVisible = false }
            }

            if client.library.servers.isEmpty {
                emptyLocationsSection
            } else {
                if client.library.source != nil {
                    subscriptionSection
                }
                locationsControlBarSection
                filterSection
                if filteredServers.isEmpty {
                    Section {
                        ContentUnavailableView(
                            filter == .favorites ? "Нет избранных локаций" : "Ничего не найдено",
                            systemImage: filter == .favorites ? "star" : "magnifyingglass",
                            description: Text("Попробуйте изменить фильтр или поисковый запрос.")
                        )
                        .listRowBackground(Color.clear)
                    }
                } else if locationsGrid {
                    groupedLocationsGridSections
                } else {
                    groupedLocationsListSections
                }
            }

            Section {
                Color.clear
                    .frame(height: 68)
                    .listRowBackground(Color.clear)
            }
        }
        .listStyle(.insetGrouped)
        .softScrollEdge()
        .scrollDismissesKeyboard(.interactively)
        .refreshable {
            await client.pullToRefresh()
        }

        if client.library.servers.isEmpty {
            list
        } else {
            list.searchable(
                text: $search,
                placement: .navigationBarDrawer(displayMode: .automatic),
                prompt: "Локация или протокол"
            )
        }
    }

    private func sanitizeActiveFilter() {
        if filter == .favorites && !client.library.servers.contains(where: \.favorite) {
            filter = .all
        } else if filter == .smart && !client.library.servers.contains(where: \.isSmart) {
            filter = .all
        }
    }

    // MARK: - Compact Connection Action in Toolbar (1:1 Android CompactConnectionAction)

    private var compactToolbarConnectButton: some View {
        let connected = client.status == .connected
        let transitioning = client.vpnBusy || (!client.inactive && !connected)
        return Button {
            latencyTask?.cancel()
            client.runVPN {
                try await client.toggle(dns: dns, killSwitch: killSwitch)
            }
        } label: {
            if transitioning {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: connected ? "power.circle.fill" : "power.circle")
                    .foregroundStyle(connected ? Color.drugLime : Color.drugLeaf)
            }
        }
        .disabled(client.vpnBusy || client.status == .disconnecting)
        .accessibilityLabel(connected ? "Отключить VPN" : "Подключить VPN")
    }

    // MARK: - Floating Liquid Glass FAB Menu (1:1 Android ConnectionFabMenu)

    private var floatingImportFAB: some View {
        LiquidGlassGroup(spacing: 12) {
            VStack(alignment: .trailing, spacing: 10) {
                if fabExpanded {
                    Button {
                        fabExpanded = false
                        scanningQR = true
                    } label: {
                        Label("Сканировать QR", systemImage: "qrcode.viewfinder")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .liquidGlassCapsule(interactive: true)
                    }
                    .buttonStyle(.plain)
                    .disabled(cannotEditLocations)
                    .glassMorphID("fab.qr", in: fabGlass)
                    .glassMorphTransition(reduceMotion: reduceMotion)

                    Button {
                        fabExpanded = false
                        if let clip = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !clip.isEmpty {
                            raw = clip
                        }
                        importing = true
                    } label: {
                        Label("Вставить из буфера", systemImage: "doc.on.clipboard")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .liquidGlassCapsule(interactive: true)
                    }
                    .buttonStyle(.plain)
                    .disabled(cannotEditLocations)
                    .glassMorphID("fab.paste", in: fabGlass)
                    .glassMorphTransition(reduceMotion: reduceMotion)
                }

                Button {
                    withAnimation(reduceMotion ? .none : .spring(response: 0.32, dampingFraction: 0.80)) {
                        fabExpanded.toggle()
                    }
                } label: {
                    Image(systemName: fabExpanded ? "xmark" : "plus")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(fabExpanded ? Color.primary : Color.drugLeaf)
                        .frame(width: 54, height: 54)
                        .contentShape(Circle())
                        .liquidGlassOrb(tint: .drugLeaf, active: fabExpanded)
                }
                .buttonStyle(.plain)
                .disabled(cannotEditLocations)
                .sensoryFeedback(.selection, trigger: fabExpanded)
                .glassMorphID("fab.main", in: fabGlass)
                .accessibilityLabel(fabExpanded ? "Закрыть меню импорта" : "Быстрый импорт профиля")
            }
            .padding(.trailing, 18)
            .padding(.bottom, 14)
        }
    }

    // MARK: - Locations Section Controls (1:1 Android SectionHeader: Ping, Grid/List, Sync)

    private var locationsControlBarSection: some View {
        Section {
            HStack(spacing: 10) {
                Text("Локации")
                    .font(.title3.weight(.bold))
                Spacer()
                Button {
                    if testing {
                        latencyTask?.cancel()
                    } else {
                        measureAll()
                    }
                } label: {
                    Image(systemName: testing ? "stop.circle.fill" : "speedometer")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(testing ? Color.orange : Color.drugLeaf)
                        .frame(width: 36, height: 36)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(filteredServers.isEmpty)
                .accessibilityLabel(testing ? "Остановить замер задержки" : "Измерить задержку")

                Button {
                    withAnimation(reduceMotion ? .none : .snappy(duration: 0.25)) {
                        locationsGrid.toggle()
                    }
                } label: {
                    Image(systemName: locationsGrid ? "list.bullet" : "square.grid.2x2")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Color.primary)
                        .frame(width: 36, height: 36)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: Circle())
                }
                .buttonStyle(.plain)
                .sensoryFeedback(.selection, trigger: locationsGrid)
                .accessibilityLabel(locationsGrid ? "Переключить на список" : "Переключить на сетку")

                if client.library.source != nil {
                    Button {
                        client.run { try await client.reload() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(cannotEditLocations ? Color.secondary : Color.primary)
                            .frame(width: 36, height: 36)
                            .background(Color(uiColor: .secondarySystemGroupedBackground), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(cannotEditLocations)
                    .accessibilityLabel("Обновить подписку")
                }
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 2, leading: 4, bottom: 2, trailing: 4))
        }
    }

    private var locationsMenu: some View {
        Menu {
            Button(testing ? "Остановить замер" : "Измерить задержку", systemImage: testing ? "stop.circle" : "speedometer") {
                if testing { latencyTask?.cancel() } else { measureAll() }
            }
            .disabled(!testing && filteredServers.isEmpty)

            Button(locationsGrid ? "Вид: Список" : "Вид: Сетка", systemImage: locationsGrid ? "list.bullet" : "square.grid.2x2") {
                locationsGrid.toggle()
            }

            if client.library.source != nil {
                Button("Обновить подписку", systemImage: "arrow.clockwise") {
                    client.run { try await client.reload() }
                }
                .disabled(cannotEditLocations)
            }

            if !client.library.servers.isEmpty {
                Divider()
                Button("Удалить подписку и серверы", systemImage: "trash", role: .destructive) {
                    confirmation = .removeAllLocations
                }
                .disabled(cannotEditLocations)
            }
        } label: {
            Label("Действия", systemImage: "ellipsis.circle")
        }
        .accessibilityLabel("Действия")
    }

    // MARK: - Parallel Latency Measurement

    func measureAll() {
        guard !testing else { return }
        let targets = filteredServers
        guard !targets.isEmpty else { return }
        testing = true
        latencyTask?.cancel()
        latencyTask = Task {
            defer {
                testing = false
                latencyTask = nil
            }
            let maxConcurrency = 5
            var iterator = targets.makeIterator()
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
                    if client.library.servers.contains(where: { $0.id == id }) {
                        latency[id] = ms
                    }
                    if !Task.isCancelled, let next = iterator.next() {
                        group.addTask {
                            let nextMs = (try? await next.measure()) ?? -1
                            return (next.id, nextMs)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Liquid Glass Hero VPN Control (Zero Manual Stroke, Matched Geometry Morph)

    private var connectionHero: some View {
        let connected = client.status == .connected
        let transitioning = client.vpnBusy || (!client.inactive && !connected)
        let statusTint: Color = connected ? .drugLime : transitioning ? .drugMint : .drugLeaf
        let actionTitle: String = {
            if client.current == nil && client.inactive { return "Добавить профиль" }
            if client.inactive { return "Подключить" }
            if client.status == .connecting { return "Отмена" }
            return "Отключить"
        }()

        return LiquidGlassGroup(spacing: 16) {
            VStack(spacing: 16) {
                HStack(spacing: 6) {
                    Image(systemName: connected ? "checkmark.shield.fill" : transitioning ? "arrow.triangle.2.circlepath" : "shield")
                        .symbolRenderingMode(.hierarchical)
                    Text(client.label)
                        .contentTransition(reduceMotion ? .identity : .opacity)
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(connected ? Color.drugLime : transitioning ? Color.drugMint : Color.secondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .liquidGlassCapsule(tint: connected ? .drugMint : nil)
                .glassMorphID("hero.status", in: heroGlass)

                Button {
                    latencyTask?.cancel()
                    if client.current == nil && client.inactive {
                        importing = true
                    } else {
                        client.runVPN {
                            try await client.toggle(dns: dns, killSwitch: killSwitch)
                        }
                    }
                } label: {
                    ZStack {
                        if transitioning {
                            ProgressView()
                                .controlSize(.large)
                                .tint(Color.drugMint)
                                .transition(reduceMotion ? .identity : .opacity.combined(with: .scale(scale: 0.90)))
                        } else {
                            Image(systemName: "power")
                                .font(.system(size: 46, weight: .semibold, design: .rounded))
                                .foregroundStyle(LinearGradient(
                                    colors: connected ? [Color.drugLime, .drugLeaf] : [Color.drugLeaf, .drugMint],
                                    startPoint: .topLeading, endPoint: .bottomTrailing
                                ))
                                .scaleEffect(reduceMotion || !connected ? 1 : 1.05)
                                .transition(reduceMotion ? .identity : .opacity.combined(with: .scale(scale: 0.86)))
                        }
                    }
                    .frame(width: 136, height: 136)
                    .contentShape(Circle())
                    .liquidGlassOrb(tint: statusTint, active: connected)
                    .scaleEffect(reduceMotion || !transitioning ? 1 : 0.95)
                    .animation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.80), value: transitioning)
                }
                .buttonStyle(.plain)
                .disabled(client.vpnBusy || client.status == .disconnecting)
                .sensoryFeedback(.impact(flexibility: .soft), trigger: client.status)
                .glassMorphID("hero.orb", in: heroGlass)
                .accessibilityLabel(actionTitle)
                .accessibilityValue(client.current?.title ?? "Локация не выбрана")
                .accessibilityHint(connected ? "Нажмите, чтобы отключить VPN" : "Нажмите, чтобы подключить VPN")

                VStack(spacing: 4) {
                    Text(actionTitle)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)

                    if let server = client.current {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 6) {
                                Text(server.title)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                if server.isSmart {
                                    ContentBadgePill("Smart", symbol: "sparkles", tone: .accent)
                                }
                            }
                            VStack(spacing: 4) {
                                Text(server.title)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                                if server.isSmart {
                                    ContentBadgePill("Smart", symbol: "sparkles", tone: .accent)
                                }
                            }
                        }
                    }
                }

                if connected, let start = client.started {
                    SessionMetrics(start: start, counters: client.bytes.map { formatBytes($0) })
                        .glassMorphID("hero.metrics", in: heroGlass)
                        .glassMorphTransition(reduceMotion: reduceMotion)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.95)))
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .animation(motion, value: client.status)
            .animation(motion, value: client.vpnBusy)
        }
    }

    // MARK: - Empty State & Subscription Usage

    private var emptyLocationsSection: some View {
        Section {
            VStack(spacing: 14) {
                Image(systemName: "network.badge.shield.half.filled")
                    .font(.system(size: 40))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color.drugLeaf)

                VStack(spacing: 4) {
                    Text("Добавьте локации VPN")
                        .font(.headline)
                    Text("Войдите в аккаунт iDrug для автоматической загрузки Smart-маршрутов или импортируйте ссылку вручную.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                VStack(spacing: 10) {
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
                    .contentPrimaryButton()
                    .disabled(client.signedIn && cannotEditLocations)

                    Button {
                        importing = true
                    } label: {
                        Label("Импортировать профиль", systemImage: "plus.circle")
                            .frame(maxWidth: .infinity)
                    }
                    .contentSecondaryButton()
                    .disabled(cannotEditLocations)
                }
            }
            .padding(.vertical, 10)
        }
    }

    private var subscriptionSection: some View {
        let usage = client.library.usage
        return Section {
            DisclosureGroup(isExpanded: $expanded) {
                if let date = usage?.until {
                    LabeledContent("Действует до", value: formatRuDate(date))
                } else if client.library.official, !client.expiry.isEmpty {
                    LabeledContent("Действует до", value: formatISODate(client.expiry))
                }
                if let host = client.library.source?.host {
                    LabeledContent("Источник", value: host)
                }
                Button("Обновить сейчас", systemImage: "arrow.clockwise") {
                    client.run { try await client.reload() }
                }
                .disabled(cannotEditLocations)
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label(client.library.official ? "Подписка iDrug" : "Внешняя подписка", systemImage: "sparkles.rectangle.stack")
                            .font(.subheadline.weight(.semibold))
                            .symbolRenderingMode(.hierarchical)
                        Spacer()
                        Text("\(client.library.servers.count) лок.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let used = usage?.used {
                        Text(formatBytes(used) + (usage?.total.map { " из " + formatBytes($0) } ?? " · без лимита"))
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
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
            }
        }
    }

    var filteredServers: [Server] {
        client.library.servers.filter { item in
            let matchesFilter: Bool = switch filter {
            case .all: true
            case .smart: item.isSmart
            case .favorites: item.favorite
            }
            let matchesSearch = search.isEmpty
                || (item.name + " " + item.title + " " + item.kind).localizedCaseInsensitiveContains(search)
            return matchesFilter && matchesSearch
        }
    }

    @ViewBuilder private var groupedLocationsGridSections: some View {
        let list = filteredServers
        let smartItems = list.filter(\.isSmart)
        let directItems = list.filter { !$0.isSmart }
        let columns = [GridItem(.adaptive(minimum: 152), spacing: 10)]

        if !smartItems.isEmpty {
            Section {
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(smartItems) { item in
                        serverGridCard(item)
                    }
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            } header: {
                Label("Умная маршрутизация", systemImage: "sparkles")
                    .font(.footnote.weight(.semibold))
            } footer: {
                if filter != .favorites {
                    Text("Российские сайты напрямую, зарубежные и AI-сервисы через VPN.")
                }
            }
        }

        if !directItems.isEmpty {
            let grouped = Dictionary(grouping: directItems, by: \.family)
            ForEach(grouped.keys.sorted(), id: \.self) { family in
                Section {
                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(grouped[family] ?? []) { item in
                            serverGridCard(item)
                        }
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                } header: {
                    Text(family)
                }
            }
        }
    }

    private func serverGridCard(_ item: Server) -> some View {
        let selected = item.id == client.library.selected
        let connectedHere = selected && client.status == .connected

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                Text(item.flagEmoji)
                    .font(.title2)
                    .frame(width: 32, height: 32)
                    .background(Color(uiColor: .tertiarySystemFill), in: Circle())
                    .accessibilityHidden(true)

                Spacer(minLength: 4)

                HStack(spacing: 4) {
                    if item.favorite {
                        Image(systemName: "star.fill")
                            .font(.caption2)
                            .foregroundStyle(.yellow)
                    }
                    Menu {
                        serverMenuButtons(item)
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Меню \(item.displayNameWithoutFlag)")
                }
            }

            Text(item.displayNameWithoutFlag)
                .font(.subheadline.weight(selected ? .semibold : .medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 4) {
                Text(item.family)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(item.isSmart ? Color.drugMint : Color.secondary)
                if let detail = item.metadataDetail {
                    Text("·").font(.caption2).foregroundStyle(.tertiary)
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 2)
                if let ms = latency[item.id] {
                    latencyBadge(ms)
                } else if connectedHere {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(Color.drugLime)
                } else if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(Color.drugLeaf)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 112, alignment: .topLeading)
        .background(
            selected ? Color.drugLeaf.opacity(0.14) : Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 20, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(
                    connectedHere ? Color.drugLime : selected ? Color.drugLeaf.opacity(0.65) : Color.clear,
                    lineWidth: selected ? 1.5 : 0
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .onTapGesture {
            guard !client.vpnBusy else { return }
            client.selectServer(item.id, dns: dns, killSwitch: killSwitch)
        }
        .contextMenu {
            serverMenuButtons(item)
        }
        .sensoryFeedback(.selection, trigger: selected)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    @ViewBuilder private var groupedLocationsListSections: some View {
        let list = filteredServers
        let smartItems = list.filter(\.isSmart)
        let directItems = list.filter { !$0.isSmart }

        if !smartItems.isEmpty {
            Section {
                ForEach(smartItems) { item in
                    serverRow(item)
                }
            } header: {
                Label("Умная маршрутизация", systemImage: "sparkles")
                    .font(.footnote.weight(.semibold))
            } footer: {
                if filter != .favorites {
                    Text("Российские сайты напрямую, зарубежные и AI-сервисы через VPN.")
                }
            }
        }

        if !directItems.isEmpty {
            let grouped = Dictionary(grouping: directItems, by: \.family)
            ForEach(grouped.keys.sorted(), id: \.self) { family in
                Section {
                    ForEach(grouped[family] ?? []) { item in
                        serverRow(item)
                    }
                } header: {
                    Text(family)
                }
            }
        }
    }

    private func serverRow(_ item: Server) -> some View {
        let selected = item.id == client.library.selected
        let connectedHere = selected && client.status == .connected

        return Button {
            guard !client.vpnBusy else { return }
            client.selectServer(item.id, dns: dns, killSwitch: killSwitch)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .scaleEffect(reduceMotion || !selected ? 1 : 1.06)
                    .animation(motion, value: selected)
                    .font(.title3)
                    .foregroundStyle(connectedHere ? Color.drugLime : selected ? Color.drugLeaf : Color.secondary.opacity(0.35))
                    .symbolRenderingMode(.hierarchical)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(item.title)
                            .font(.body.weight(selected ? .semibold : .regular))
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)

                        if item.favorite {
                            Image(systemName: "star.fill")
                                .font(.caption2)
                                .foregroundStyle(.yellow)
                        }
                    }

                    HStack(spacing: 6) {
                        if item.isSmart {
                            Text("Smart")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color.drugMint)
                            Text("·").foregroundStyle(.tertiary)
                        }
                        Text(item.family)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let detail = item.metadataDetail {
                            Text("·").foregroundStyle(.tertiary)
                            Text(detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Spacer(minLength: 4)

                if let ms = latency[item.id] {
                    latencyBadge(ms)
                }
            }
            .padding(.vertical, 3)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.selection, trigger: selected)
        .accessibilityAddTraits(selected ? .isSelected : [])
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
                confirmation = .deleteServer(item)
            } label: {
                Label("Удалить", systemImage: "trash")
            }
            .disabled(cannotEditLocations)

            Button {
                Task { latency[item.id] = (try? await item.measure()) ?? -1 }
            } label: {
                Label("Пинг", systemImage: "speedometer")
            }
            .tint(.drugLeaf)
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
            Task { latency[item.id] = (try? await item.measure()) ?? -1 }
        } label: {
            Label("Проверить задержку", systemImage: "speedometer")
        }

        Button {
            inspectingServer = item
        } label: {
            Label("Параметры профиля", systemImage: "doc.text.magnifyingglass")
        }

        Divider()

        Button(role: .destructive) {
            confirmation = .deleteServer(item)
        } label: {
            Label("Удалить локацию", systemImage: "trash")
        }
        .disabled(cannotEditLocations)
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
        Text(ms < 0 ? "—" : "\(ms) мс")
            .font(.caption2.monospacedDigit().weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(color.opacity(0.13), in: Capsule())
    }

    func formatRuDate(_ date: Date) -> String {
        date.formatted(.dateTime.day().month(.abbreviated).year().locale(Locale(identifier: "ru_RU")))
    }

    func formatISODate(_ raw: String) -> String {
        let prefix = String(raw.prefix(10))
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd"
        if let date = fmt.date(from: prefix) {
            return formatRuDate(date)
        }
        return prefix
    }

    func formatBytes<T: BinaryInteger>(_ count: T) -> String {
        if count == 0 { return "0 Б" }
        var n = Double(count), i = 0
        let units = ["Б", "КБ", "МБ", "ГБ", "ТБ", "ПБ"]
        while n >= 1024 && i < units.count - 1 {
            n /= 1024
            i += 1
        }
        return n.formatted(
            .number
                .locale(Locale(identifier: "ru_RU"))
                .precision(.fractionLength(i == 0 ? 0 : 1))
        ) + " " + units[i]
    }
}

struct ServerInspectorSheet: View {
    let server: Server
    @Environment(\.dismiss) private var dismiss

    private var endpointText: String {
        if let ep = server.endpointAddress() {
            return "\(ep.host):\(ep.port)"
        }
        return "Встроенная конфигурация"
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Основное") {
                    LabeledContent("Название", value: server.title)
                    LabeledContent("Протокол", value: server.family)
                    if let transport = server.metadataDetail {
                        LabeledContent("Транспорт", value: transport)
                    }
                    LabeledContent("Режим", value: server.isSmart ? "Smart-маршрутизация" : "Прямой туннель")
                    LabeledContent("Узел", value: endpointText)
                    LabeledContent("Размер профиля", value: "\(max(1, server.config.count / 1024)) КиБ")
                }
                Section {
                    Text("Секретные ключи, UUID и пароли скрыты из предпросмотра для безопасности.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Параметры профиля")
            .navigationBarTitleDisplayMode(.inline)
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
