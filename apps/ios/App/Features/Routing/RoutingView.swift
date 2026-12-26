import Network
import SwiftUI

struct RoutingView: View {
    @ObservedObject var client: Client
    @AppStorage("dns") private var dns = DNSPolicy.defaultAddress
    @AppStorage("killSwitch") private var killSwitch = false
    @AppStorage("ruleSniffer") private var ruleSniffer = true
    @AppStorage("ruleDnsHijack") private var ruleDnsHijack = true
    @AppStorage("ruleBlockQuic") private var ruleBlockQuic = false

    var body: some View {
        Form {
            SiteSettings(client: client)
            Section {
                NavigationLink {
                    DNSSelection(dns: $dns)
                } label: {
                    LabeledContent("DNS-сервер") {
                        Text(verbatim: DNSSelection.providerName(for: dns) ?? dns)
                            .privacySensitive()
                    }
                    .labeledContentStyle(AdaptiveValueStyle())
                }
                .accessibilityIdentifier("routes.dns")
            } footer: {
                Text("DNS, маршрутизация и системные правила обновятся при следующем подключении из приложения. При запуске через iOS используется последний сохранённый профиль.")
                    .accessibilityIdentifier("routes.dns.application")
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
                .labeledContentStyle(AdaptiveValueStyle())
            if let date = client.geoDate {
                LabeledContent("Проверено", value: date.formatted(date: .numeric, time: .shortened))
                    .labeledContentStyle(AdaptiveValueStyle())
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
            Text("Для профилей Smart автоматическая проверка доступна раз в сутки при отключённом VPN.")
            #endif
        }
    }
}

private struct DNSSelection: View {
    @Binding var dns: String
    @State private var customDnsDraft: String?
    @FocusState private var editing: Bool

    private struct Preset: Identifiable {
        let name: String
        let id: String
    }

    private static let presets = [
        Preset(name: "AdGuard DNS", id: DNSPolicy.adGuard),
        Preset(name: String(localized: "Яндекс DNS"), id: DNSPolicy.yandex)
    ]

    static func providerName(for dns: String) -> String? {
        presets.first { $0.id == dns }?.name
    }

    private var validAddress: String? {
        let trimmed = (customDnsDraft ?? dns).trimmingCharacters(in: .whitespacesAndNewlines)
        guard IPv4Address(trimmed) != nil || IPv6Address(trimmed) != nil else { return nil }
        return trimmed
    }

    private func commitAddress() {
        // A prefix can be a valid IP while the user is still typing.
        // Never install it if the final value is invalid.
        guard customDnsDraft != nil, let validAddress else { return }
        if dns != validAddress { dns = validAddress }
        customDnsDraft = nil
    }

    var body: some View {
        let address = validAddress
        let selected = address ?? dns
        Form {
            Section {
                Picker("DNS-сервер", selection: Binding(
                    get: { selected },
                    set: { value in
                        customDnsDraft = nil
                        dns = value
                        editing = false
                    }
                )) {
                    ForEach(Self.presets) { preset in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: preset.name)
                            Text(verbatim: preset.id)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                        .tag(preset.id)
                    }
                    if Self.providerName(for: selected) == nil {
                        Text("Свой DNS").tag(selected)
                    }
                }
                .labelsHidden()
                .pickerStyle(.inline)
            } footer: {
                Text("Подключитесь из приложения, чтобы применить новый DNS. При запуске через iOS используется последний сохранённый профиль. DNS-серверы и правила профиля могут иметь приоритет.")
                    .accessibilityIdentifier("routes.dns.explanation")
            }
            Section {
                TextField("IPv4 / IPv6", text: Binding(
                    get: { customDnsDraft ?? dns },
                    set: { customDnsDraft = $0 }
                ))
                    .keyboardType(.asciiCapable)
                    .submitLabel(.done)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .focused($editing)
                    .accessibilityLabel("Свой DNS")
                    .accessibilityIdentifier("routes.dns.custom")
                    .privacySensitive()
                    .onSubmit {
                        commitAddress()
                        editing = false
                    }
            } header: {
                Text("Свой DNS")
            } footer: {
                if address == nil {
                    Label("Адрес не сохранён. Проверьте формат IPv4 или IPv6.", systemImage: "exclamationmark.triangle")
                } else {
                    Text("Укажите IPv4 или IPv6 адрес. Некорректный ввод не перезапишет рабочий DNS.")
                }
            }
        }
        .navigationTitle("DNS-сервер")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { commitAddress() }
        .scrollDismissesKeyboard(.interactively)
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

struct DomainRulesView: View {
    @Binding var rejected: RulesText?
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .callout) private var editorHeight: CGFloat = 110
    @AppStorage("directSites") private var directSites = ""
    @AppStorage("proxySites") private var proxySites = ""
    @State private var directDraft: String?
    @State private var proxyDraft: String?
    @State private var editorMode = RulesEditorMode.list
    @State private var addingTarget: RuleTarget?
    enum Field: Hashable, Sendable { case direct, proxy }
    @FocusState private var field: Field?
    @State private var invalid: Field?
    @State private var clearingRules = false
    @State private var showRulesError = false
    static let rulesError: LocalizedStringKey = "Изменения не сохранены. Проверьте формат доменов и лимиты списка (512 доменов, 32 КиБ)."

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

    struct RulesText: Equatable, Sendable {
        let direct: String
        let proxy: String

        var invalidField: Field? {
            if (try? SitePolicy.validateDomains(direct)) == nil { return .direct }
            if (try? SitePolicy.validateDomains(proxy)) == nil { return .proxy }
            return nil
        }

        @concurrent func validateAfterTyping() async throws -> Field? {
            try await Task.sleep(for: .milliseconds(200))
            try Task.checkCancellation()
            return invalidField
        }
    }

    private var rulesText: RulesText {
        RulesText(direct: directDraft ?? directSites, proxy: proxyDraft ?? proxySites)
    }

    private func edit(_ text: String, in target: Field) {
        // A pasted file must not survive as a multi-megabyte rejected draft.
        // Reject the whole edit, leaving the previous text intact.
        guard text.utf8.count <= SitePolicy.domainInputByteLimit else {
            showRulesError = true
            return
        }
        switch target {
        case .direct: directDraft = text
        case .proxy: proxyDraft = text
        }
    }

    // Both rulesets must be usable by SitePolicy before either reaches the
    // next VPN connection. A half-typed domain must never break a working list.
    @discardableResult private func commitRules() -> Bool {
        guard directDraft != nil || proxyDraft != nil else { return true }
        if let failure = rulesText.invalidField {
            invalid = failure
            return false
        }
        if let directDraft, directDraft != directSites { directSites = directDraft }
        if let proxyDraft, proxyDraft != proxySites { proxySites = proxyDraft }
        discardDraft()
        return true
    }

    private func discardDraft() {
        rejected = nil
        invalid = nil
        directDraft = nil
        proxyDraft = nil
    }

    var body: some View {
        let preview = editorMode == .text ? rulesText : nil
        Form {
            Section {
                Picker("Формат редактора", selection: Binding(
                    get: { editorMode },
                    set: { mode in
                        guard mode == .text || commitRules() else {
                            showRulesError = true
                            return
                        }
                        editorMode = mode
                    }
                )) {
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
                    TextEditor(text: Binding(
                        get: { directDraft ?? directSites },
                        set: { edit($0, in: .direct) }
                    ))
                        .focused($field, equals: .direct)
                        .accessibilityLabel("Домены без VPN")
                        .accessibilityIdentifier("routes.domains.direct")
                        .privacySensitive()
                        .font(.callout.monospaced())
                        .frame(minHeight: editorHeight)
                        .keyboardType(.asciiCapable)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    if invalid == .direct { validationMessage }
                }
                Section("Всегда через VPN (по одному в строке)") {
                    TextEditor(text: Binding(
                        get: { proxyDraft ?? proxySites },
                        set: { edit($0, in: .proxy) }
                    ))
                        .focused($field, equals: .proxy)
                        .accessibilityLabel("Домены через VPN")
                        .accessibilityIdentifier("routes.domains.proxy")
                        .privacySensitive()
                        .font(.callout.monospaced())
                        .frame(minHeight: editorHeight)
                        .keyboardType(.asciiCapable)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    if invalid == .proxy { validationMessage }
                }
            }
        }
        .navigationTitle("Правила доменов")
        .navigationBarTitleDisplayMode(.inline)
        // Avoid parsing and sorting both lists during each body evaluation.
        // This feedback is advisory. Commit always validates the latest input synchronously.
        .task(id: preview) {
            guard let preview else { return }
            do {
                let result = try await preview.validateAfterTyping()
                guard !Task.isCancelled, preview == rulesText, invalid != result else { return }
                invalid = result
            } catch { return } // A new edit or leaving this screen cancelled the preview.
        }
        .onAppear {
            guard let rejected, directDraft == nil, proxyDraft == nil else { return }
            directDraft = rejected.direct
            proxyDraft = rejected.proxy
            editorMode = .text
        }
        .onDisappear {
            // Back and the interactive pop gesture follow the same path.
            // Keep both fields in the parent only if validation failed.
            if !commitRules() { rejected = rulesText }
        }
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                presetsMenu
            }
            ToolbarItemGroup(placement: .keyboard) {
                if field != nil && addingTarget == nil {
                    Spacer()
                    Button("Готово") {
                        if !commitRules() { showRulesError = true }
                        field = nil
                    }
                }
            }
        }
        .sheet(item: $addingTarget) { target in
            AddDomainSheet(target: target) { draft in
                addDomain(draft, to: target)
            }
        }
        .alert("Правила доменов", isPresented: $showRulesError) {
            Button("ОК", role: .cancel) {}
        } message: {
            Text(Self.rulesError)
        }
    }

    @ViewBuilder private var validationMessage: some View {
        Label {
            Text(Self.rulesError)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .accessibilityHidden(true)
        }
        .font(.footnote)
        .accessibilityIdentifier("routes.domains.invalid")
        if directDraft != nil || proxyDraft != nil {
            Button("Отмена", role: .cancel) {
                field = nil
                discardDraft()
            }
            .accessibilityIdentifier("routes.domains.cancel")
        }
    }

    private func domainListSection(title: LocalizedStringKey, items: [String], target: RuleTarget) -> some View {
        Section {
            if items.isEmpty {
                Text("Нет пользовательских доменов")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            // A list may contain 512 entries. Keep Add next to its section heading.
            Button {
                addingTarget = target
            } label: {
                Label("Добавить домен", systemImage: "plus.circle.fill")
            }
            .accessibilityValue(Text(target.title))
            ForEach(items, id: \.self) { domain in
                Text(verbatim: domain)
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
        } header: {
            HStack {
                Text(title)
                Spacer()
                if !items.isEmpty {
                    Text(verbatim: items.count.formatted())
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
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
                discardDraft()
                directSites = ""
                proxySites = ""
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Будут удалены все добавленные вручную домены. Правила профиля сохранятся.")
        }
    }

    // Keep keystrokes local to the sheet. The parent sorts up to 512 domains per list.
    private struct AddDomainSheet: View {
        let target: RuleTarget
        let submit: (String) -> LocalizedStringKey?
        @Environment(\.dismiss) private var dismiss
        @Environment(\.dynamicTypeSize) private var typeSize
        @FocusState private var addingDomain: Bool
        @State private var newDomain = ""
        @State private var domainError: LocalizedStringKey?

        var body: some View {
            NavigationStack {
                Form {
                    Section {
                        TextField("example.com", text: $newDomain)
                            .keyboardType(.asciiCapable)
                            .submitLabel(.done)
                            .focused($addingDomain)
                            .accessibilityLabel("Домен")
                            .privacySensitive()
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .onChange(of: newDomain) { _ in
                                if domainError != nil { domainError = nil }
                            }
                            .onSubmit { domainError = submit(newDomain) }
                    } header: {
                        Text(target.title)
                    } footer: {
                        if let domainError {
                            Label {
                                Text(domainError).foregroundStyle(.primary)
                            } icon: {
                                Image(systemName: "exclamationmark.triangle")
                                    .foregroundStyle(.red)
                                    .accessibilityHidden(true)
                            }
                        } else {
                            Text("Введите домен без https:// (можно несколько через пробел или запятую). Правило действует и на поддомены.")
                        }
                    }
                }
                .scrollDismissesKeyboard(.interactively)
                .onAppear { addingDomain = true }
                .onDisappear { addingDomain = false }
                .navigationTitle("Новый домен")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Отмена") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Добавить") { domainError = submit(newDomain) }
                            .disabled(newDomain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }

    private func addDomain(_ newDomain: String, to target: RuleTarget) -> LocalizedStringKey? {
        guard addingTarget == target else { return nil }
        guard newDomain.utf8.count <= SitePolicy.domainInputByteLimit else { return Self.rulesError }
        let cleaned = normalizeDomainInput(newDomain)
        do {
            let parsed = try SitePolicy.domains(cleaned).map { String($0.dropFirst("domain:".count)) }
            guard !parsed.isEmpty else { return "Введите хотя бы один домен." }
            guard mergePreset(parsed, into: target) else { return Self.rulesError }
            addingTarget = nil
            return nil
        } catch {
            return "Некорректный домен. Используйте формат example.com без схемы и пути."
        }
    }

    private func normalizeDomainInput(_ raw: String) -> String {
        raw.lowercased()
            .split { $0.isWhitespace || $0 == "," }
            .map { token in
                var part = token
                if part.hasPrefix("https://") { part = part.dropFirst(8) }
                else if part.hasPrefix("http://") { part = part.dropFirst(7) }
                return String(part.prefix(while: { $0 != "/" && $0 != "?" && $0 != "#" }))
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

    @discardableResult private func mergePreset(_ additions: [String], into target: RuleTarget) -> Bool {
        guard commitRules() else {
            showRulesError = true
            return false
        }
        var current = Set(target == .direct ? directList : proxyList)
        for item in additions { current.insert(item.lowercased()) }
        let joined = current.sorted().joined(separator: "\n")
        guard (try? SitePolicy.validateDomains(joined)) != nil else {
            if addingTarget == nil { showRulesError = true }
            return false
        }
        if target == .direct { directSites = joined } else { proxySites = joined }
        return true
    }

    private func removeDomain(_ domain: String, from target: RuleTarget) {
        let updated = (target == .direct ? directList : proxyList)
            .filter { $0 != domain }
            .joined(separator: "\n")
        if target == .direct { directSites = updated } else { proxySites = updated }
    }
}
