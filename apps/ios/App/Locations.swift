import NetworkExtension
import SwiftUI

extension Server {
    var family: String {
        kind.components(separatedBy: " · ").first ?? kind
    }

    var transportLabel: String {
        let parts = kind.components(separatedBy: " · ")
        return parts.count > 1 ? parts[1] : kind
    }

    private var hasLeadingFlagEmoji: Bool {
        guard let first = name.unicodeScalars.first else { return false }
        return (0x1F1E6...0x1F1FF).contains(first.value)
    }

    var title: String {
        let cleaned = name
            .replacingOccurrences(of: "🍏", with: "")
            .replacingOccurrences(of: "🧠", with: "")
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        if hasLeadingFlagEmoji { return cleaned }

        let flags: [(String, String)] = [
            ("Лучший", "🇪🇺"), ("Германия", "🇩🇪"), ("Берлин", "🇩🇪"), ("Франкфурт", "🇩🇪"),
            ("Нидерланды", "🇳🇱"), ("Амстердам", "🇳🇱"), ("Финляндия", "🇫🇮"), ("Хельсинки", "🇫🇮"),
            ("Швейцария", "🇨🇭"), ("Цюрих", "🇨🇭"), ("Норвегия", "🇳🇴"), ("Осло", "🇳🇴"),
            ("Великобритания", "🇬🇧"), ("Лондон", "🇬🇧"), ("Болгария", "🇧🇬"), ("София", "🇧🇬"),
            ("Польша", "🇵🇱"), ("Варшава", "🇵🇱"), ("Чехия", "🇨🇿"), ("Прага", "🇨🇿"),
            ("Испания", "🇪🇸"), ("Мадрид", "🇪🇸"), ("Франция", "🇫🇷"), ("Париж", "🇫🇷"),
            ("Швеция", "🇸🇪"), ("Стокгольм", "🇸🇪"), ("Австрия", "🇦🇹"), ("Вена", "🇦🇹"),
            ("Италия", "🇮🇹"), ("Милан", "🇮🇹"), ("Латвия", "🇱🇻"), ("Эстония", "🇪🇪"),
            ("Россия", "🇷🇺"), ("Москва", "🇷🇺"), ("Турция", "🇹🇷"), ("Стамбул", "🇹🇷"),
            ("США", "🇺🇸"), ("Канада", "🇨🇦"), ("Япония", "🇯🇵"), ("Сингапур", "🇸🇬"),
            ("Казахстан", "🇰🇿")
        ]
        for (keyword, flag) in flags where cleaned.localizedCaseInsensitiveContains(keyword) {
            return "\(flag) \(cleaned)"
        }
        return cleaned
    }
}

extension Root {
    var home: some View {
        List {
            Section {
                connectionHero
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
            }

            if client.library.servers.isEmpty {
                emptyLocationsSection
            } else {
                if client.library.source != nil {
                    subscriptionSection
                }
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
                } else {
                    groupedLocationsSections
                }
            }
        }
        .listStyle(.insetGrouped)
        .searchable(
            text: $search,
            placement: .navigationBarDrawer(displayMode: .automatic),
            prompt: "Локация или протокол"
        )
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("iDrug")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("Добавить", systemImage: "plus") {
                    importing = true
                }
                .disabled(cannotEditLocations)
                .accessibilityIdentifier("import.add")
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                supportToolbarButton
                if client.busy || testing {
                    ProgressView()
                } else {
                    locationsMenu
                }
            }
        }
        .refreshable {
            await client.pullToRefresh()
        }
        .onChange(of: client.library.servers.map(\.id)) { _, ids in
            let existing = Set(ids)
            latency = latency.filter { existing.contains($0.key) }
        }
    }

    private var locationsMenu: some View {
        Menu {
            Button("Измерить задержку", systemImage: "speedometer") {
                measureAll()
            }
            .disabled(testing || filteredServers.isEmpty)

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

    // MARK: - Liquid Glass Hero VPN Control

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
                        .contentTransition(.symbolEffect(.replace))
                    Text(client.label)
                        .contentTransition(.opacity)
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(connected ? Color.drugLime : transitioning ? Color.drugMint : Color.secondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .liquidGlassCapsule(tint: connected ? .drugMint : nil)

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
                                    startPoint: .topLeading, endPoint: .bottomTrailing))
                                .scaleEffect(reduceMotion || !connected ? 1 : 1.06)
                                .transition(reduceMotion ? .identity : .opacity.combined(with: .scale(scale: 0.84)))
                                .contentTransition(.symbolEffect(.replace))
                        }
                    }
                    .frame(width: 132, height: 132)
                    .contentShape(Circle())
                    .liquidGlassOrb(tint: statusTint, active: connected)
                    .overlay {
                        Circle()
                            .trim(from: 0, to: connected ? 1 : 0)
                            .stroke(LinearGradient(colors: [.drugLime, .drugMint], startPoint: .top, endPoint: .bottom),
                                    style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .opacity(connected ? 0.72 : 0)
                            .animation(reduceMotion ? nil : .easeInOut(duration: 0.58), value: connected)
                            .allowsHitTesting(false)
                    }
                    .scaleEffect(reduceMotion || !transitioning ? 1 : 0.94)
                    .animation(reduceMotion ? nil : .spring(duration: 0.48, bounce: 0.10), value: transitioning)
                }
                .buttonStyle(.plain)
                .disabled(client.vpnBusy || client.status == .disconnecting)
                .sensoryFeedback(.impact(flexibility: .soft), trigger: client.status)
                .accessibilityLabel(actionTitle)

                VStack(spacing: 4) {
                    Text(actionTitle)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)

                    if let server = client.current {
                        HStack(spacing: 6) {
                            Text(server.title)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            if server.isSmart {
                                Label("Smart", systemImage: "sparkles")
                                    .labelStyle(.titleAndIcon)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(Color.drugMint)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.drugMint.opacity(0.12), in: Capsule())
                            }
                        }
                    }
                }

                if connected, let start = client.started {
                    SessionMetrics(start: start, counters: client.bytes.map { formatBytes($0) })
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

                LiquidGlassGroup(spacing: 10) {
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
                        .glassPrimaryButton()

                        Button {
                            importing = true
                        } label: {
                            Label("Импортировать профиль", systemImage: "plus.circle")
                                .frame(maxWidth: .infinity)
                        }
                        .glassSecondaryButton()
                    }
                }
            }
            .padding(.vertical, 10)
            .disabled(cannotEditLocations)
        }
    }

    private var subscriptionSection: some View {
        let usage = client.library.usage
        return Section {
            DisclosureGroup(isExpanded: $expanded) {
                if let date = usage?.until {
                    LabeledContent(
                        "Действует до",
                        value: date.formatted(.dateTime.day().month(.abbreviated).year().locale(Locale(identifier: "ru_RU")))
                    )
                } else if !client.expiry.isEmpty {
                    LabeledContent("Действует до", value: String(client.expiry.prefix(10)))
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
                        Label("Подписка", systemImage: "sparkles.rectangle.stack")
                            .font(.subheadline.weight(.semibold))
                            .symbolRenderingMode(.hierarchical)
                        Spacer()
                        Text("\(client.library.servers.count) лок.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let used = usage?.used {
                        Text(formatBytes(used) + (usage?.total.map { " из " + formatBytes($0) } ?? ""))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let total = usage?.total, total > 0 {
                            ProgressView(value: Double(min(used, total)), total: Double(total))
                        }
                    }
                }
                .padding(.vertical, 3)
            }
        }
    }

    // MARK: - Filter & Location Sections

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
                    Text("Избранные").tag(LocationFilter.favorites)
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

    @ViewBuilder private var groupedLocationsSections: some View {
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
                    Text("Маршруты зависят от профиля и ваших правил в настройках сайтов.")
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
                    .contentTransition(.symbolEffect(.replace))
                    .scaleEffect(reduceMotion || !selected ? 1 : 1.08)
                    .animation(motion, value: selected)
                    .font(.title3)
                    .foregroundStyle(connectedHere ? Color.drugMint : selected ? Color.drugLeaf : Color.secondary.opacity(0.35))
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
                        if item.transportLabel != item.family {
                            Text("·").foregroundStyle(.tertiary)
                            Text(item.transportLabel)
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

            Divider()

            Button(role: .destructive) {
                confirmation = .deleteServer(item)
            } label: {
                Label("Удалить локацию", systemImage: "trash")
            }
            .disabled(cannotEditLocations)
        }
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
            .font(.caption.monospacedDigit().weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.12), in: Capsule())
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
