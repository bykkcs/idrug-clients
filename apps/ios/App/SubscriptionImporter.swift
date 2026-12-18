import SwiftUI
import UniformTypeIdentifiers

@concurrent
private func readProfileFile(_ url: URL) async throws -> String {
    try Task.checkCancellation()
    let access = url.startAccessingSecurityScopedResource()
    defer { if access { url.stopAccessingSecurityScopedResource() } }
    let metadata = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
    guard metadata.isRegularFile == true, let size = metadata.fileSize,
          size > 0, size <= SubscriptionParser.maxImportBytes else { throw SubscriptionError.invalid }
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    guard let data = try file.read(upToCount: size + 1), data.count == size,
          let text = String(data: data, encoding: .utf8) else { throw SubscriptionError.invalid }
    try Task.checkCancellation()
    return text
}

struct SubscriptionImporter: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var client: Client
    @AppStorage("hwid") private var hwid = 1
    @State private var raw = ""
    @State private var allowedHWIDOrigin: String?
    @Environment(\.scenePhase) private var phase
    @State private var choosingFile = false
    @State private var selectedFile: URL?
    @State private var submitting = false
    @State private var fileFailed = false
    @FocusState private var editing: Bool

    private func partnerOrigin(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        return "\(host):\(url.port ?? 443)"
    }

    // MARK: - Importer Sheet

    var body: some View {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedLink = trimmed.prefix(8).lowercased().hasPrefix("https://") ? URL(string: trimmed) : nil
        let validLink = parsedLink.flatMap { partnerOrigin($0) != nil ? $0 : nil }
        let origin = validLink.flatMap { partnerOrigin($0) }
        let partnerConsent = Binding<Bool>(
            get: { origin != nil && allowedHWIDOrigin == origin },
            set: { allowedHWIDOrigin = $0 ? origin : nil }
        )

        return NavigationStack {
            Form {
                Section {
                    ZStack(alignment: .topLeading) {
                        if raw.isEmpty {
                            Text("Ссылка подписки, URI или JSON")
                                .font(.callout.monospaced())
                                .foregroundStyle(.tertiary)
                                .padding(.top, 8)
                                .padding(.leading, 4)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                        TextEditor(text: $raw)
                            .scrollContentBackground(.hidden)
                            .font(.callout.monospaced())
                            .frame(minHeight: 112)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .focused($editing)
                            .accessibilityLabel("Ссылка подписки, URI или JSON")
                            .privacySensitive()
                            .redacted(reason: phase == .active ? [] : .privacy)
                            .accessibilityIdentifier("subscription.input")
                    }

                    PasteButton(payloadType: String.self) { values in
                        raw = values.first ?? ""
                    }
                    if selectedFile != nil { ProgressView("Чтение файла…") }
                    if submitting { ProgressView("Добавление профиля…") }
                    if fileFailed {
                        Label("Не удалось прочитать файл. Выберите текстовый файл конфигурации.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("Поддерживаются Smart-маршруты iDrug, Xray JSON, VLESS/VMess/Trojan/Shadowsocks, Clash, sing-box, WireGuard и AmneziaWG.")
                }

                Section {
                    QRImport(raw: $raw)
                    Button("Выбрать файл", systemImage: "doc.badge.plus") { choosingFile = true }
                }

                if let link = validLink,
                   SubscriptionIdentity.trusted(link) || hwid != 0 {
                    Section("Идентификация устройства") {
                        if SubscriptionIdentity.trusted(link) {
                            Label(
                                hwid == 0
                                    ? "Передача HWID отключена в настройках"
                                    : hwid == 2
                                        ? "Используется отдельный HWID для домена iDrug"
                                        : "Используется защищённый HWID iDrug",
                                systemImage: "checkmark.shield"
                            )
                            .foregroundStyle(.secondary)
                        } else {
                            if let origin, let host = link.host, !host.contains(":"),
                               host.contains(where: { $0.isLetter }) {
                                LabeledContent("Получатель HWID", value: origin)
                                    .privacySensitive()
                                    .redacted(reason: phase == .active ? [] : .privacy)
                            }
                            Toggle("Передавать HWID этому серверу", isOn: partnerConsent)
                            Text("Для этого сервера создаётся отдельный идентификатор. Токен аккаунта iDrug не передаётся.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .disabled(submitting || selectedFile != nil)
            .onChange(of: raw) { _ in if fileFailed { fileFailed = false } }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Импорт")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Готово") { editing = false }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }.disabled(submitting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Добавить") {
                        let text = raw
                        let allowed = hwid != 0 && origin != nil && allowedHWIDOrigin == origin
                        editing = false
                        client.run {
                            submitting = true
                            do {
                                try await client.install(text, partnerHWID: allowed)
                                dismiss()
                            } catch {
                                submitting = false
                                throw error
                            }
                        }
                    }
                    .fontWeight(.semibold)
                    .disabled(trimmed.isEmpty || selectedFile != nil || submitting || client.locationChangesBlocked)
                    .accessibilityIdentifier("import.submit")
                }
            }
        }
        .interactiveDismissDisabled(submitting)
        .alert("Импорт", isPresented: Binding(
            get: { !submitting && client.warning != nil },
            set: { if !$0 { client.warning = nil } }
        )) {
            Button("ОК", role: .cancel) {}
        } message: {
            Text(client.warning ?? "")
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.data]) { selection in
            do {
                selectedFile = try selection.get()
                fileFailed = false
            } catch {
                if (error as NSError).code != NSUserCancelledError { fileFailed = true }
            }
        }
        .task(id: selectedFile) { [selectedFile] in
            guard let selectedFile else { return }
            do {
                let text = try await readProfileFile(selectedFile)
                try Task.checkCancellation()
                raw = text
            } catch {
                guard !Task.isCancelled else { return }
                fileFailed = true
            }
            self.selectedFile = nil
        }
        .onAppear {
            #if DEBUG
            if let fixture = ProcessInfo.processInfo.environment["IOS_IMPORT_FIXTURE"] {
                raw = fixture
            }
            #endif
        }
    }
}
