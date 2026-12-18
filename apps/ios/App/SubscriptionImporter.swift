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

// Keep multiline configuration editing on UIKit's main actor. The crash log
// shows TextKit 2 configuring viewport fragments on a SwiftUI display thread.
@MainActor
private struct ProfileTextInput: UIViewRepresentable {
    @Binding var text: String
    @Binding var editing: Bool
    @Environment(\.isEnabled) private var isEnabled

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, editing: $editing)
    }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView(usingTextLayoutManager: false)
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.autocorrectionType = .no
        view.autocapitalizationType = .none
        view.spellCheckingType = .no
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no
        view.accessibilityLabel = String(localized: "Ссылка подписки, URI или JSON")
        view.accessibilityIdentifier = "subscription.input"
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        if view.isEditable != isEnabled { view.isEditable = isEnabled }
        if !isEnabled || !editing {
            if view.isFirstResponder { view.resignFirstResponder() }
        }
        // Do not reset the selection or interrupt marked text on every keystroke.
        if view.markedTextRange == nil && view.text != text {
            view.text = text
        }
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        private let text: Binding<String>
        private let editing: Binding<Bool>

        init(text: Binding<String>, editing: Binding<Bool>) {
            self.text = text
            self.editing = editing
        }

        func textViewDidBeginEditing(_ textView: UITextView) { editing.wrappedValue = true }
        func textViewDidEndEditing(_ textView: UITextView) {
            if editing.wrappedValue { editing.wrappedValue = false }
        }
        func textViewDidChange(_ textView: UITextView) { text.wrappedValue = textView.text }
    }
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
    @State private var editing = false
    @State private var expandedInput = false
    @ScaledMetric(relativeTo: .body) private var inputHeight: CGFloat = 120

    private func partnerOrigin(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        return "\(host):\(url.port ?? 443)"
    }

    // MARK: - Importer Sheet

    var body: some View {
        let input = raw.drop(while: { $0.isWhitespace })
        let parsedLink = input.prefix(8).lowercased() == "https://"
            ? URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)) : nil
        let validLink = parsedLink.flatMap { partnerOrigin($0) != nil ? $0 : nil }
        let origin = validLink.flatMap { partnerOrigin($0) }
        let partnerConsent = Binding<Bool>(
            get: { origin != nil && allowedHWIDOrigin == origin },
            set: { allowedHWIDOrigin = $0 ? origin : nil }
        )

        return NavigationStack {
            Form {
                Section {
                    // TextKit can allocate a second attributed copy of a multi-MB file.
                    // Keep the entire value for import, and build the editor only on request.
                    if raw.utf8.count > 64 * 1024 && !editing && !expandedInput {
                        LabeledContent("Размер профиля", value: Usage.displayBytes(raw.utf8.count))
                        Button("Редактировать") { expandedInput = true }
                        Button("Очистить", role: .destructive) { raw = "" }
                    } else {
                        ZStack(alignment: .topLeading) {
                            if raw.isEmpty {
                                Text("Ссылка подписки, URI или JSON")
                                    .font(.body)
                                    .foregroundStyle(.tertiary)
                                    .padding(.top, 8)
                                    .padding(.leading, 4)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                            ProfileTextInput(text: $raw, editing: $editing)
                                .frame(height: min(inputHeight, 240))
                                .privacySensitive()
                                .opacity(phase == .active ? 1 : 0)
                                .accessibilityHidden(phase != .active)
                        }
                    }

                    PasteButton(payloadType: String.self) { values in
                        guard let value = values.first, !value.isEmpty else { return }
                        Task { @MainActor in
                            guard !submitting, selectedFile == nil else { return }
                            editing = false
                            expandedInput = false
                            raw = value
                        }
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
            .onChange(of: raw) { value in
                if fileFailed { fileFailed = false }
                if value.isEmpty { expandedInput = false }
            }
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
                    .disabled(input.isEmpty || selectedFile != nil || submitting || client.locationChangesBlocked)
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
            Task { @MainActor in
                guard !submitting else { return }
                do {
                    selectedFile = try selection.get()
                    fileFailed = false
                } catch {
                    if (error as NSError).code != NSUserCancelledError { fileFailed = true }
                }
            }
        }
        .task(id: selectedFile) { [selectedFile] in
            guard let selectedFile else { return }
            do {
                let text = try await readProfileFile(selectedFile)
                try Task.checkCancellation()
                expandedInput = false
                editing = false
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
