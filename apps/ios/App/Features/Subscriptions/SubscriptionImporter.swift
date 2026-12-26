import SwiftUI
import UIKit
import UniformTypeIdentifiers

@concurrent
private func validatedImport(_ value: String) async throws -> SubscriptionInput {
    try Task.checkCancellation()
    let input = try SubscriptionInput(value)
    try Task.checkCancellation()
    return input
}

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

enum SubscriptionImportSource: Equatable {
    case clipboard, qr, closingQR, file, reading(URL), confirming, installing
    case changeURL(UUID, UUID?)

    var isWorking: Bool {
        switch self {
        case .clipboard, .reading, .installing: true
        default: false
        }
    }
}

// Present from the stable tab root. Menu rows disappear as soon as the user picks a source.
@MainActor
struct SubscriptionImporter: ViewModifier {
    // The URL editor observes the library while presented. The root modifier
    // only needs the client to execute an explicit import.
    let client: Client
    @Binding var source: SubscriptionImportSource?
    @ObservedObject var preference = Vault.subscriptionHWID
    private var hwid: Int { (preference.mode ?? .disabled).rawValue }
    @State private var scanned: String?
    @State private var review: SubscriptionInput?

    private func showing(_ item: SubscriptionImportSource) -> Binding<Bool> {
        Binding(get: { source == item }, set: { presented in
            guard !presented, source == item else { return }
            source = nil
            if item == .confirming { review = nil }
        })
    }

    private struct URLChange: Identifiable {
        let id: UUID
        let generation: UUID?
    }

    private var editingURL: Binding<URLChange?> {
        Binding(get: {
            guard case let .changeURL(id, generation) = source else { return nil }
            return URLChange(id: id, generation: generation)
        }, set: { item in
            // Dismissal may finish after the import has already started.
            if item == nil, case .changeURL = source { source = nil }
        })
    }

    func body(content: Content) -> some View {
        content
            .sheet(item: editingURL) { request in
                SubscriptionURLSheet(client: client, id: request.id, generation: request.generation, hwid: hwid) { input, consent in
                    install(input, shareHWID: consent, replacing: request.id, generation: request.generation)
                }
            }
            .sheet(isPresented: showing(.qr), onDismiss: finishScan) {
                LiveQRScannerSheet { code in
                    guard source == .qr, scanned == nil else { return }
                    scanned = code
                    source = .closingQR
                }
            }
            .fileImporter(isPresented: showing(.file), allowedContentTypes: [.data]) { selection in
                Task { @MainActor in
                    guard source == .file || source == nil else { return }
                    switch selection {
                    case .success(let url):
                        source = .reading(url)
                    case .failure(let error):
                        source = nil
                        if (error as NSError).code != NSUserCancelledError { fileError() }
                    }
                }
            }
            .task(id: source) { [source] in
                if source != nil && preference.mode == nil { _ = try? preference.current() }
                switch source {
                case .clipboard:
                    guard !Task.isCancelled, self.source == source, let value = paste() else { return }
                    await receive(value, from: .clipboard)
                case .reading(let url):
                    do {
                        let value = try await readProfileFile(url)
                        await receive(value, from: .reading(url))
                    } catch {
                        guard !Task.isCancelled, self.source == source else { return }
                        fileError()
                    }
                default: break
                }
            }
            .alert("Добавить профиль?", isPresented: showing(.confirming), presenting: review) { input in
                if input.external && hwid != 0 {
                    Button("Добавить без HWID") { install(input) }
                    Button("Добавить с отдельным HWID") { install(input, shareHWID: true) }
                } else {
                    Button("Добавить") { install(input) }
                }
                Button("Отмена", role: .cancel) {}
            } message: { input in
                Text(details(input))
            }
    }

    private func paste() -> String? {
        // Access the pasteboard exclusively in response to the explicit menu command.
        #if DEBUG
        if let fixture = ProcessInfo.processInfo.environment["IOS_IMPORT_FIXTURE"] {
            return fixture
        }
        #endif
        let board = UIPasteboard.general
        let value = board.hasStrings ? board.string : board.url?.absoluteString
        guard let value, !value.isEmpty else {
            source = nil
            client.warning = String(localized: "Скопируйте ссылку или конфигурацию и разрешите вставку.")
            return nil
        }
        return value
    }

    private func finishScan() {
        guard let code = scanned else { return }
        scanned = nil
        guard source == .closingQR else { return }
        do {
            review = try SubscriptionInput(code)
            source = .confirming
        } catch {
            inputError(error)
        }
    }

    private func fileError() {
        source = nil
        client.warning = String(localized: "Не удалось прочитать файл. Выберите текстовый файл конфигурации.")
    }

    private func inputError(_ error: Error) {
        source = nil
        client.warning = NSLocalizedString(error.localizedDescription, comment: "Subscription input")
    }

    private func receive(_ value: String, from expected: SubscriptionImportSource) async {
        do {
            // Files and the clipboard can contain a whole 32 MiB configuration.
            let input = try await validatedImport(value)
            guard !Task.isCancelled, source == expected else { return }
            if input.external {
                review = input
                source = .confirming
            } else {
                install(input)
            }
        } catch {
            guard !Task.isCancelled, source == expected else { return }
            inputError(error)
        }
    }

    private func details(_ input: SubscriptionInput) -> String {
        var lines: [String] = []
        if let origin = input.origin {
            lines.append(String(localized: "Сервер \(origin)"))
            if preference.mode == nil {
                lines.append(String(localized: "Не удалось получить доступ к HWID. Разблокируйте iPhone и повторите попытку."))
            } else if input.external && hwid != 0 {
                lines.append(String(localized: "Для этого сервера создаётся отдельный идентификатор. Токен аккаунта iDrug не передаётся."))
            } else if hwid == 0 {
                lines.append(String(localized: "Передача HWID отключена в настройках"))
            } else {
                lines.append(hwid == 2 ? String(localized: "Используется отдельный HWID для домена iDrug")
                                       : String(localized: "Используется защищённый HWID iDrug"))
            }
        }
        if lines.isEmpty { return String(localized: "Импортировать конфигурацию из QR-кода?") }
        return lines.joined(separator: "\n\n")
    }

    private func install(_ input: SubscriptionInput, shareHWID: Bool = false, replacing id: UUID? = nil, generation: UUID? = nil) {
        review = nil
        guard !client.busy, !client.loginActive else {
            source = nil
            client.warning = String(localized: "Импорт сейчас недоступен. Повторите попытку.")
            return
        }
        let allowed = shareHWID && input.external && hwid != 0
        source = .installing
        client.run {
            defer { source = nil }
            try await client.install(input, partnerHWID: allowed, replacing: id, generation: generation)
        }
    }
}

/// Never prefill a subscription URL containing a token. Consent for a
/// third-party HWID is specific to the new host, not inherited from the list.
private struct SubscriptionURLSheet: View {
    @ObservedObject var client: Client
    let id: UUID
    let generation: UUID?
    let hwid: Int
    let save: (SubscriptionInput, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var consentedOrigin: String?
    @FocusState private var editing: Bool

    private var input: SubscriptionInput? {
        guard draft.utf8.count <= SubscriptionInput.maxURLBytes, let value = try? SubscriptionInput(draft), value.url != nil else { return nil }
        return value
    }

    var body: some View {
        let value = input
        let subscription = try? client.library.custom(id, generation: generation)
        let validList = subscription != nil
        let duplicate = value?.url.map { url in
            client.library.subscriptions.contains { $0.id != id && $0.source == url }
        } ?? false
        return NavigationStack {
            Form {
                Section {
                    SecureField("Новая HTTPS-ссылка", text: $draft)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($editing)
                        .submitLabel(.done)
                        .onSubmit { editing = false }
                        .privacySensitive()
                        .accessibilityIdentifier("subscription.url")
                    if let origin = value?.origin {
                        Text("Сервер \(origin)")
                            .fixedSize(horizontal: false, vertical: true)
                            .privacySensitive()
                    }
                } header: {
                    if let subscription {
                        Text(verbatim: subscription.cardTitle)
                            .textCase(nil)
                            .fixedSize(horizontal: false, vertical: true)
                            .privacySensitive()
                    }
                } footer: {
                    if !validList {
                        Label("Список изменился. Повторите действие.", systemImage: "exclamationmark.triangle")
                    } else if duplicate {
                        Label("Эта ссылка уже добавлена.", systemImage: "exclamationmark.triangle")
                    } else if !draft.isEmpty && value == nil {
                        Label("Введите ссылку, начинающуюся с https://", systemImage: "exclamationmark.triangle")
                    } else {
                        Text("Локации этой подписки изменятся только после успешной загрузки.")
                    }
                }
                if let origin = value?.origin, value?.external == true, hwid != 0 {
                    Section {
                        Toggle("Передавать HWID этому серверу", isOn: Binding(
                            get: { consentedOrigin == origin },
                            set: { consentedOrigin = $0 ? origin : nil }
                        ))
                    } footer: {
                        Text("Для этого сервера создаётся отдельный идентификатор. Токен аккаунта iDrug не передаётся.")
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Изменить URL")
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: value?.origin) { _ in consentedOrigin = nil }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") {
                        guard let value, value.url == input?.url, validList, !duplicate,
                              !client.locationChangesBlocked else { return }
                        save(value, consentedOrigin != nil && value.origin == consentedOrigin)
                    }
                    .disabled(value == nil || !validList || duplicate || client.locationChangesBlocked)
                }
            }
        }
    }
}
