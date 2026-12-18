import SwiftUI
import UIKit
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

enum SubscriptionImportSource: Equatable {
    case clipboard, qr, closingQR, file, reading(URL), confirming, installing
    case changeURL(UUID, UUID?)

    var isWorking: Bool {
        switch self {
        case .reading, .installing: true
        default: false
        }
    }
}

// Present from the stable tab root. Menu rows disappear as soon as the user picks a source.
@MainActor
struct SubscriptionImporter: ViewModifier {
    @ObservedObject var client: Client
    @Binding var source: SubscriptionImportSource?
    @AppStorage("hwid") private var hwid = 1
    @State private var scanned: String?
    @State private var review: SubscriptionInput?

    private func showing(_ item: SubscriptionImportSource) -> Binding<Bool> {
        Binding(get: { source == item }, set: { presented in
            guard !presented, source == item else { return }
            source = nil
            if item == .confirming { review = nil }
        })
    }

    private var editingURL: Binding<Bool> {
        Binding(get: {
            if case .changeURL = source { return true }
            return false
        }, set: { presented in
            if !presented, case .changeURL = source { source = nil }
        })
    }

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: editingURL) {
                if case let .changeURL(id, generation) = source {
                    SubscriptionURLSheet(client: client, id: id, generation: generation, hwid: hwid) { input, consent in
                        install(input, shareHWID: consent, replacing: id, generation: generation)
                    }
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
                switch source {
                case .clipboard:
                    guard !Task.isCancelled else { return }
                    paste()
                case .reading(let url):
                    do {
                        let value = try await readProfileFile(url)
                        try Task.checkCancellation()
                        receive(value)
                    } catch {
                        guard !Task.isCancelled else { return }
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

    private func paste() {
        // Access the pasteboard exclusively in response to the explicit menu command.
        #if DEBUG
        if let fixture = ProcessInfo.processInfo.environment["IOS_IMPORT_FIXTURE"] {
            receive(fixture)
            return
        }
        #endif
        let board = UIPasteboard.general
        let value = board.hasStrings ? board.string : board.url?.absoluteString
        guard let value, !value.isEmpty else {
            source = nil
            client.warning = String(localized: "Скопируйте ссылку или конфигурацию и разрешите вставку.")
            return
        }
        receive(value)
    }

    private func finishScan() {
        guard let code = scanned else { return }
        scanned = nil
        receive(code, fromQR: true)
    }

    private func fileError() {
        source = nil
        client.warning = String(localized: "Не удалось прочитать файл. Выберите текстовый файл конфигурации.")
    }

    private func receive(_ value: String, fromQR: Bool = false) {
        do {
            let input = try SubscriptionInput(value)
            if fromQR || input.external {
                review = input
                source = .confirming
            } else {
                install(input)
            }
        } catch {
            source = nil
            client.warning = NSLocalizedString(error.localizedDescription, comment: "Subscription input")
        }
    }

    private func details(_ input: SubscriptionInput) -> String {
        var lines: [String] = []
        if let origin = input.origin {
            lines.append(String(localized: "Сервер \(origin)"))
            if input.external && hwid != 0 {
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
    @State private var shareHWID = false

    private var input: SubscriptionInput? {
        guard draft.utf8.count <= 8192, let value = try? SubscriptionInput(draft), value.url != nil else { return nil }
        return value
    }

    var body: some View {
        let value = input
        let validList = (try? client.library.custom(id, generation: generation)) != nil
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
                        .privacySensitive()
                        .accessibilityIdentifier("subscription.url")
                    if let origin = value?.origin {
                        Text("Сервер \(origin)")
                        if value?.external == true && hwid != 0 {
                            Toggle("Передавать HWID этому серверу", isOn: $shareHWID)
                        }
                    }
                } footer: {
                    if !validList {
                        Text("Список изменился. Повторите действие.")
                    } else if duplicate {
                        Text("Эта ссылка уже добавлена.")
                    } else if !draft.isEmpty && value == nil {
                        Text("Введите ссылку, начинающуюся с https://")
                    } else {
                        Text("Локации этой подписки изменятся только после успешной загрузки.")
                    }
                }
            }
            .navigationTitle("Изменить URL")
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: value?.origin) { _ in shareHWID = false }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") {
                        guard let value, validList, !duplicate, !client.locationChangesBlocked else { return }
                        save(value, shareHWID)
                    }
                    .disabled(value == nil || !validList || duplicate || client.locationChangesBlocked)
                }
            }
        }
    }
}
