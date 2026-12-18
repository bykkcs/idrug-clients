import Network
import SwiftUI

struct RoutingView: View {
    @ObservedObject var client: Client
    @AppStorage("globalSites") private var globalSites = false
    @AppStorage("dns") private var dns = "1.1.1.1"
    @AppStorage("killSwitch") private var killSwitch = false
    @AppStorage("ruleSniffer") private var ruleSniffer = true
    @AppStorage("ruleDnsHijack") private var ruleDnsHijack = true
    @AppStorage("ruleBlockQuic") private var ruleBlockQuic = false

    var body: some View {
        Form {
            Section {
                Picker("Режим сайтов", selection: $globalSites) {
                    Text("По профилю").tag(false)
                    Text("Всё через VPN").tag(true)
                }
                .pickerStyle(.menu)
                .adaptiveSelectionHaptic(trigger: globalSites)

                if !globalSites {
                    NavigationLink("Правила доменов") { DomainRulesView() }
                }

                NavigationLink {
                    DNSSelection(dns: $dns)
                } label: {
                    LabeledContent("DNS-сервер") {
                        Text(verbatim: DNSSelection.providerName(for: dns) ?? dns)
                            .privacySensitive()
                    }
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    if globalSites {
                        Text("Весь трафик идёт через VPN, прямые правила профиля отключаются (балансировка сохраняется).")
                    } else {
                        Text("Используются Smart-правила выбранного профиля и ваши пользовательские домены с приоритетом.")
                    }
                    if client.vpnLoaded && !client.inactive {
                        Label("Изменения маршрутизации и DNS вступят в силу при следующем подключении.", systemImage: "info.circle.fill")
                    }
                }
            }
            systemRulesSection
            smartGeoSection
        }
        .navigationTitle("Маршруты")
        .navigationBarTitleDisplayMode(.large)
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
            LabeledContent("Источник баз", value: client.geoSummary)
            if let date = client.geoDate {
                LabeledContent("Проверено", value: date.formatted(date: .numeric, time: .shortened))
            }
            Button {
                Task { await client.refreshGeo(manual: true) }
            } label: {
                if client.geoBusy {
                    ProgressView("Обновление…")
                } else {
                    Label("Обновить базы Smart", systemImage: "arrow.triangle.2.circlepath")
                }
            }
            .disabled(client.geoBusy)

            if let failure = client.geoFailure {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
            }
        } header: {
            Text("Smart · GeoIP и GeoSite")
        } footer: {
            #if targetEnvironment(simulator)
            Text("В симуляторе базы Smart обновляются вручную.")
            #else
            Text("Для профилей Smart автоматическая проверка доступна раз в сутки при отключённом VPN. Изменения вступят в силу при следующем подключении.")
            #endif
        }
    }
}

private struct DNSSelection: View {
    @Binding var dns: String
    @State private var customDnsDraft = ""
    @FocusState private var editing: Bool

    private struct Preset: Identifiable {
        let name: String
        let id: String
    }

    private static let presets = [
        Preset(name: "Cloudflare", id: "1.1.1.1"),
        Preset(name: "Google", id: "8.8.8.8"),
        Preset(name: "Quad9", id: "9.9.9.9"),
        Preset(name: "AdGuard DNS", id: "94.140.14.14")
    ]

    static func providerName(for dns: String) -> String? {
        presets.first { $0.id == dns }?.name
    }

    private var dnsValid: Bool {
        let trimmed = dns.trimmingCharacters(in: .whitespacesAndNewlines)
        return IPv4Address(trimmed) != nil || IPv6Address(trimmed) != nil
    }

    var body: some View {
        Form {
            Section {
                Picker("DNS-сервер", selection: $dns) {
                    ForEach(Self.presets) { preset in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: preset.name)
                            Text(verbatim: preset.id)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .tag(preset.id)
                    }
                    if Self.providerName(for: dns) == nil {
                        Text("Свой DNS").tag(dns)
                    }
                }
                .labelsHidden()
                .pickerStyle(.inline)
                .onChange(of: dns) { next in
                    if customDnsDraft != next { customDnsDraft = next }
                }
            }
            Section {
                TextField("1.1.1.1", text: $customDnsDraft)
                    .keyboardType(.asciiCapable)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .focused($editing)
                    .accessibilityLabel("Свой DNS")
                    .privacySensitive()
                    .onChange(of: customDnsDraft) { next in
                        let cleaned = next.trimmingCharacters(in: .whitespacesAndNewlines)
                        if IPv4Address(cleaned) != nil || IPv6Address(cleaned) != nil {
                            dns = cleaned
                        }
                    }
            } header: {
                Text("Свой DNS")
            } footer: {
                if !dnsValid || customDnsDraft.trimmingCharacters(in: .whitespacesAndNewlines) != dns {
                    Label("Адрес не сохранён. Проверьте формат IPv4 или IPv6.", systemImage: "exclamationmark.triangle")
                } else {
                    Text("Укажите IPv4 или IPv6 адрес. Некорректный ввод не перезапишет рабочий DNS.")
                }
            }
        }
        .navigationTitle("DNS-сервер")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { customDnsDraft = dns }
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Готово") { editing = false }
            }
        }
    }
}

private enum RulesEditorMode: Int, CaseIterable, Identifiable {
    case list = 0
    case text = 1

    var id: Int { rawValue }
    var title: LocalizedStringKey {
        switch self {
        case .list: "Список"
        case .text: "Текст"
        }
    }
}

private struct DomainRulesView: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage("directSites") private var directSites = ""
    @AppStorage("proxySites") private var proxySites = ""
    @State private var editorMode = RulesEditorMode.list
    @State private var addingTarget: RuleTarget?
    @State private var newDomain = ""
    @State private var domainError: LocalizedStringKey?
    private enum Field: Hashable { case direct, proxy }
    @FocusState private var field: Field?
    @State private var clearingRules = false

    enum RuleTarget: String, Identifiable {
        case direct, proxy
        var id: String { rawValue }
        var title: LocalizedStringKey { self == .direct ? "Напрямую (без VPN)" : "Всегда через VPN" }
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
                Picker("Формат редактора", selection: $editorMode) {
                    ForEach(RulesEditorMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .adaptivePickerStyle(compact: typeSize < .xxLarge)
                .listRowBackground(Color.clear)
            }

            if editorMode == .list {
                domainListSection(
                    title: "Напрямую (без VPN)",
                    items: directList,
                    target: .direct
                )
                domainListSection(
                    title: "Всегда через VPN",
                    items: proxyList,
                    target: .proxy
                )
            } else {
                Section("Напрямую (по одному в строке)") {
                    TextEditor(text: $directSites)
                        .focused($field, equals: .direct)
                        .accessibilityLabel("Домены без VPN")
                        .privacySensitive()
                        .font(.callout.monospaced())
                        .frame(minHeight: 110)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
                Section("Всегда через VPN (по одному в строке)") {
                    TextEditor(text: $proxySites)
                        .focused($field, equals: .proxy)
                        .accessibilityLabel("Домены через VPN")
                        .privacySensitive()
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
        .navigationTitle("Правила доменов")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                presetsMenu
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Готово") { field = nil }
            }
        }
        .sheet(item: $addingTarget) { target in
            addDomainSheet(for: target)
        }
    }

    private func domainListSection(title: LocalizedStringKey, items: [String], target: RuleTarget) -> some View {
        Section {
            if items.isEmpty {
                Text("Нет пользовательских доменов")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(items, id: \.self) { domain in
                    Text(domain)
                        .font(.body.monospaced())
                        .privacySensitive()
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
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
                    Text(verbatim: items.count.formatted())
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        } footer: {
            if target == .direct {
                Text("Указанные домены и их поддомены пойдут напрямую мимо VPN.")
            } else {
                Text("При совпадении списков приоритет всегда у «Всегда через VPN».")
            }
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
                clearingRules = true
            }
        } label: {
            Label("Пресеты", systemImage: "wand.and.stars")
        }
        .confirmationDialog("Очистить оба списка?", isPresented: $clearingRules, titleVisibility: .visible) {
            Button("Очистить", role: .destructive) {
                directSites = ""
                proxySites = ""
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Будут удалены все добавленные вручную домены. Правила профиля сохранятся.")
        }
    }

    private func addDomainSheet(for target: RuleTarget) -> some View {
        NavigationStack {
            Form {
                Section {
                    TextField("example.com", text: $newDomain)
                        .keyboardType(.asciiCapable)
                        .accessibilityLabel("Домен")
                        .privacySensitive()
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } header: {
                    Text(target.title)
                } footer: {
                    Text("Введите домен без https:// (можно несколько через пробел или запятую). Правило действует и на поддомены.")
                }
                if let domainError {
                    Section {
                        Label(domainError, systemImage: "exclamationmark.triangle")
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
        .presentationDetents([.medium, .large])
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
