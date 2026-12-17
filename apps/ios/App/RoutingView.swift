import Network
import SwiftUI

enum RoutingSectionTab: Int, CaseIterable, Identifiable {
    case basics = 0
    case rules = 1

    var id: Int { rawValue }
    var title: String {
        switch self {
        case .basics: "Базовые"
        case .rules: "Правила"
        }
    }
}

enum RulesEditorMode: Int, CaseIterable, Identifiable {
    case list = 0
    case text = 1

    var id: Int { rawValue }
    var title: String {
        switch self {
        case .list: "Список"
        case .text: "Текст"
        }
    }
}

struct RoutingView: View {
    @ObservedObject var client: Client
    let onOpenSupport: () -> Void

    @AppStorage("globalSites") private var globalSites = false
    @AppStorage("directSites") private var directSites = ""
    @AppStorage("proxySites") private var proxySites = ""
    @AppStorage("dns") private var dns = "1.1.1.1"
    @AppStorage("killSwitch") private var killSwitch = false
    @AppStorage("ruleSniffer") private var ruleSniffer = true
    @AppStorage("ruleDnsHijack") private var ruleDnsHijack = true
    @AppStorage("ruleBlockQuic") private var ruleBlockQuic = false

    @State private var activeTab = RoutingSectionTab.basics
    @State private var editorMode = RulesEditorMode.list
    @State private var addingTarget: RuleTarget?
    @State private var newDomain = ""
    @State private var domainError: String?
    @State private var customDnsDraft = ""
    @State private var geoSummary = "Встроенные базы"
    @FocusState private var dnsFieldFocused: Bool

    enum RuleTarget: String, Identifiable {
        case direct, proxy
        var id: String { rawValue }
        var title: String { self == .direct ? "Напрямую (без VPN)" : "Всегда через VPN" }
    }

    private struct DnsPreset: Identifiable {
        let id: String
        let name: String
        let primary: String
        let subtitle: String
    }

    private let dnsPresets: [DnsPreset] = [
        DnsPreset(id: "1.1.1.1", name: "Cloudflare", primary: "1.1.1.1", subtitle: "1.1.1.1 · 1.0.0.1"),
        DnsPreset(id: "8.8.8.8", name: "Google", primary: "8.8.8.8", subtitle: "8.8.8.8 · 8.8.4.4"),
        DnsPreset(id: "9.9.9.9", name: "Quad9", primary: "9.9.9.9", subtitle: "9.9.9.9 · защита от фишинга"),
        DnsPreset(id: "94.140.14.14", name: "AdGuard DNS", primary: "94.140.14.14", subtitle: "94.140.14.14 · фильтрация рекламы")
    ]

    private var dnsValid: Bool {
        let trimmed = dns.trimmingCharacters(in: .whitespacesAndNewlines)
        return IPv4Address(trimmed) != nil || IPv6Address(trimmed) != nil
    }

    private var directList: [String] {
        parseDomainTokens(directSites)
    }

    private var proxyList: [String] {
        parseDomainTokens(proxySites)
    }

    private var textRulesValid: Bool {
        (try? SitePolicy.domains(directSites)) != nil && (try? SitePolicy.domains(proxySites)) != nil
    }

    var body: some View {
        Form {
            Section {
                Picker("Раздел маршрутизации", selection: $activeTab) {
                    ForEach(RoutingSectionTab.allCases) { tab in
                        Text(tab.title).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
            }

            if client.status == .connected {
                Section {
                    Label {
                        Text("Изменения маршрутизации и DNS вступят в силу при следующем подключении.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } icon: {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(Color.drugMint)
                    }
                }
            }

            websiteModeSection

            if activeTab == .basics {
                dnsProviderSection
                systemRulesSection
                smartGeoSection
            } else {
                rulesTabSections
            }
        }
        .softScrollEdge()
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Маршруты")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    onOpenSupport()
                } label: {
                    Label("Поддержка", systemImage: "bubble.left.and.bubble.right")
                }
                .tint(Color.drugMint)
                .accessibilityIdentifier("tab.support")
            }
            if activeTab == .rules && !globalSites {
                ToolbarItem(placement: .topBarLeading) {
                    presetsMenu
                }
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Готово") { dnsFieldFocused = false }
            }
        }
        .sheet(item: $addingTarget) { target in
            addDomainSheet(for: target)
        }
        .onAppear {
            customDnsDraft = dns
        }
        .task(id: client.geoDate) {
            let summary = await Task.detached(priority: .utility) { () -> String in
                if let snap = SmartGeo.cached() {
                    return "API (\(snap.count) правил)"
                }
                let bundled = Server.fallbackResources.values.reduce(0) { t, g in
                    t + g.values.reduce(0) { $0 + $1.count }
                }
                return "Встроенные (\(bundled) правил)"
            }.value
            geoSummary = summary
        }
    }

    // MARK: - Website Routing Mode (1:1 Android WebsiteRoutingPicker)

    private var websiteModeSection: some View {
        Section {
            Picker("Режим сайтов", selection: $globalSites) {
                Text("Smart / По профилю").tag(false)
                Text("Всё через VPN").tag(true)
            }
            .pickerStyle(.segmented)
            .sensoryFeedback(.selection, trigger: globalSites)
        } header: {
            Text("Маршрутизация сайтов")
        } footer: {
            Text(globalSites
                 ? "Весь трафик идёт через VPN, прямые правила профиля отключаются (балансировка сохраняется)."
                 : "Используются Smart-правила выбранного профиля и ваши пользовательские домены с приоритетом.")
        }
    }

    // MARK: - Basics Tab

    private var dnsProviderSection: some View {
        Section {
            ForEach(dnsPresets) { preset in
                Button {
                    dns = preset.primary
                    customDnsDraft = preset.primary
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(preset.name)
                                .font(.body)
                                .foregroundStyle(.primary)
                            Text(preset.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if dns.trimmingCharacters(in: .whitespacesAndNewlines) == preset.primary {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(Color.drugLeaf)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .sensoryFeedback(.selection, trigger: dns)
            }

            HStack(spacing: 10) {
                Text("Свой DNS")
                Spacer()
                TextField("1.1.1.1", text: $customDnsDraft)
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.numbersAndPunctuation)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .focused($dnsFieldFocused)
                    .onChange(of: customDnsDraft) { _, next in
                        let cleaned = next.trimmingCharacters(in: .whitespacesAndNewlines)
                        if IPv4Address(cleaned) != nil || IPv6Address(cleaned) != nil {
                            dns = cleaned
                        }
                    }
                Image(systemName: dnsValid && customDnsDraft.trimmingCharacters(in: .whitespacesAndNewlines) == dns ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(dnsValid && customDnsDraft.trimmingCharacters(in: .whitespacesAndNewlines) == dns ? Color.drugMint : Color.orange)
            }
        } header: {
            Text("DNS-сервер")
        } footer: {
            Text("Укажите IPv4 или IPv6 адрес. Некорректный ввод не перезапишет рабочий DNS.")
        }
    }

    private var systemRulesSection: some View {
        Section {
            Toggle(isOn: $ruleSniffer) {
                SettingsLabel(title: "Сниффер трафика", symbol: "magnifyingglass.circle.fill", color: .drugMint)
            }
            Toggle(isOn: $ruleDnsHijack) {
                SettingsLabel(title: "Перехват DNS (порт 53)", symbol: "network", color: .drugLeaf)
            }
            Toggle(isOn: $ruleBlockQuic) {
                SettingsLabel(title: "Блокировка QUIC (UDP 443)", symbol: "bolt.slash.fill", color: .orange)
            }
            Toggle(isOn: $killSwitch) {
                SettingsLabel(title: "Строгий туннель (Kill Switch)", symbol: "lock.shield.fill", color: .drugLime)
            }
        } header: {
            Text("Системные правила")
        } footer: {
            Text("На iOS выбор отдельных приложений недоступен без MDM, поэтому разделение трафика выполняется по доменам и Smart-базам GeoIP/GeoSite.")
        }
    }

    private var smartGeoSection: some View {
        Section {
            LabeledContent("Источник баз", value: geoSummary)
            if let date = client.geoDate {
                LabeledContent("Проверено", value: date.formatted(date: .numeric, time: .shortened))
            }
            Button {
                Task { await client.refreshGeo(manual: true) }
            } label: {
                Label(client.geoBusy ? "Обновление…" : "Обновить базы Smart", systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(client.geoBusy)

            if let failure = client.geoFailure {
                Text(failure)
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text("Smart · GeoIP и GeoSite")
        } footer: {
            Text("Базы автоматически проверяются раз в сутки и применяются при следующем запуске Smart.")
        }
    }

    // MARK: - Rules Tab (1:1 Android TrafficRules List / Raw + Presets)

    @ViewBuilder private var rulesTabSections: some View {
        if globalSites {
            Section {
                ContentUnavailableView(
                    "Режим «Всё через VPN»",
                    systemImage: "globe.badge.chevron.backward",
                    description: Text("Переключите режим на «Smart / По профилю» выше, чтобы управлять списками доменов напрямую и через VPN.")
                )
            }
        } else {
            Section {
                Picker("Формат редактора", selection: $editorMode) {
                    ForEach(RulesEditorMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
            }

            if editorMode == .list {
                domainListSection(
                    title: "Напрямую (без VPN)",
                    tone: .accent,
                    items: directList,
                    target: .direct
                )
                domainListSection(
                    title: "Всегда через VPN",
                    tone: .success,
                    items: proxyList,
                    target: .proxy
                )
            } else {
                Section("Напрямую (по одному в строке)") {
                    TextEditor(text: $directSites)
                        .font(.callout.monospaced())
                        .frame(minHeight: 110)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
                Section("Всегда через VPN (по одному в строке)") {
                    TextEditor(text: $proxySites)
                        .font(.callout.monospaced())
                        .frame(minHeight: 110)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
                if !textRulesValid {
                    Section {
                        Label("Проверьте формат доменов (латиница или Punycode, без https://, до 512 доменов).", systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
        }
    }

    private func domainListSection(title: String, tone: StatusTone, items: [String], target: RuleTarget) -> some View {
        Section {
            if items.isEmpty {
                Text("Нет пользовательских доменов")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(items, id: \.self) { domain in
                    HStack {
                        Text(domain)
                            .font(.body.monospaced())
                        Spacer()
                        ContentBadgePill(target == .direct ? "Напрямую" : "VPN", tone: tone)
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            removeDomain(domain, from: target)
                        } label: {
                            Label("Удалить", systemImage: "trash")
                        }
                    }
                }
            }
            Button {
                newDomain = ""
                domainError = nil
                addingTarget = target
            } label: {
                Label("Добавить домен", systemImage: "plus.circle.fill")
            }
        } header: {
            HStack {
                Text(title)
                Spacer()
                if !items.isEmpty {
                    Text("\(items.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        } footer: {
            Text(target == .direct
                 ? "Указанные домены и их поддомены пойдут напрямую мимо VPN."
                 : "При совпадении списков приоритет всегда у «Всегда через VPN».")
        }
    }

    private var presetsMenu: some View {
        Menu {
            Button("Российские банки → Напрямую", systemImage: "building.columns") {
                mergePreset(["sberbank.ru", "tbank.ru", "alfabank.ru", "vtb.ru", "gazprombank.ru"], into: .direct)
            }
            Button("Госуслуги и сервисы → Напрямую", systemImage: "checkmark.seal") {
                mergePreset(["gosuslugi.ru", "nalog.gov.ru", "mos.ru", "pochta.ru"], into: .direct)
            }
            Button("Маркетплейсы → Напрямую", systemImage: "bag") {
                mergePreset(["ozon.ru", "wildberries.ru", "avito.ru", "market.yandex.ru"], into: .direct)
            }
            Button("AI-сервисы → Всегда через VPN", systemImage: "sparkles") {
                mergePreset(["openai.com", "chatgpt.com", "claude.ai", "gemini.google.com"], into: .proxy)
            }
            Divider()
            Button("Очистить оба списка", systemImage: "trash", role: .destructive) {
                directSites = ""
                proxySites = ""
            }
        } label: {
            Label("Пресеты", systemImage: "wand.and.stars")
        }
    }

    private func addDomainSheet(for target: RuleTarget) -> some View {
        NavigationStack {
            Form {
                Section {
                    TextField("example.com", text: $newDomain)
                        .keyboardType(.asciiCapable)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } header: {
                    Text(target.title)
                } footer: {
                    Text("Введите домен без https:// (можно несколько через пробел или запятую). Правило действует и на поддомены.")
                }
                if let domainError {
                    Section {
                        Text(domainError)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Новый домен")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { addingTarget = nil }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Добавить") {
                        let cleaned = normalizeDomainInput(newDomain)
                        do {
                            let parsed = try SitePolicy.domains(cleaned).map { String($0.dropFirst("domain:".count)) }
                            guard !parsed.isEmpty else {
                                domainError = "Введите хотя бы один домен."
                                return
                            }
                            mergePreset(parsed, into: target)
                            addingTarget = nil
                        } catch {
                            domainError = "Некорректный домен. Используйте формат example.com без схемы и пути."
                        }
                    }
                    .fontWeight(.semibold)
                    .disabled(newDomain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
    }

    private func normalizeDomainInput(_ raw: String) -> String {
        raw.lowercased()
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
            .split { $0.isWhitespace || $0 == "," }
            .map { part in
                String(part.prefix(while: { $0 != "/" && $0 != "?" && $0 != "#" }))
            }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    private func parseDomainTokens(_ raw: String) -> [String] {
        Array(Set(
            raw.lowercased()
                .split { $0.isWhitespace || $0 == "," }
                .map(String.init)
                .filter { !$0.isEmpty }
        )).sorted()
    }

    private func mergePreset(_ additions: [String], into target: RuleTarget) {
        var current = Set(target == .direct ? directList : proxyList)
        for item in additions { current.insert(item.lowercased()) }
        let joined = current.sorted().joined(separator: "\n")
        if target == .direct { directSites = joined } else { proxySites = joined }
    }

    private func removeDomain(_ domain: String, from target: RuleTarget) {
        let updated = (target == .direct ? directList : proxyList)
            .filter { $0 != domain }
            .joined(separator: "\n")
        if target == .direct { directSites = updated } else { proxySites = updated }
    }
}
