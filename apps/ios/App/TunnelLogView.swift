import SwiftUI
import UniformTypeIdentifiers

struct TunnelLogView: View {
    @ObservedObject var client: Client
    @State private var copied = false
    @State private var confirmingClear = false
    @State private var showDetails = false
    @Environment(\.scenePhase) private var phase

    private var empty: Bool {
        client.journal.isEmpty && client.tunnelEvents.isEmpty && client.lastCrashEvents.isEmpty
    }

    var body: some View {
        List {
            Section {
                if let sample = client.appMemorySample { Text(sample).monospacedDigit() }
                if let sample = client.memorySample { Text("VPN \(sample)").monospacedDigit() }
                if let channel = client.ipcChannelName {
                    LabeledContent("Канал диагностики", value: channel)
                }
                Toggle(isOn: Binding(
                    get: { client.coreLogVerbose },
                    set: { client.setCoreLogVerbose($0) }
                )) {
                    Label("Подробный журнал", systemImage: "text.magnifyingglass")
                }
            } footer: {
                Text("Подробные события могут содержать адреса и маршруты. Они доступны только при просмотре на устройстве.")
            }

            reportSection
            if empty {
                Section {
                    EmptyStateView(String(localized: "Событий пока нет"), systemImage: "list.bullet.rectangle")
                }
            } else {
                Section {
                    Toggle("Показать исходные события", isOn: $showDetails)
                } footer: {
                    Text("Скрывайте события перед записью экрана. В сводку попадают только технические показатели.")
                }
                if showDetails {
                    logSection("Журнал приложения", entries: client.journal)
                    logSection("PacketTunnel и ядро · UTC", entries: client.tunnelEvents)
                    logSection("Последний обрыв", entries: client.lastCrashEvents)
                }
                Section {
                    Button("Очистить журнал", role: .destructive) { confirmingClear = true }
                        .confirmationDialog("Очистить журнал?", isPresented: $confirmingClear, titleVisibility: .visible) {
                            Button("Очистить", role: .destructive) { client.clearJournal() }
                            Button("Отмена", role: .cancel) {}
                        } message: {
                            Text("Сохранённые события и снимок последнего обрыва будут удалены.")
                        }
                }
            }
        }
        .navigationTitle("Журнал VPN")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: refresh) {
                    Label("Обновить", systemImage: "arrow.clockwise")
                }
            }
        }
        .onAppear { refresh() }
        .onChange(of: phase) { if $0 != .active { showDetails = false } }
        .task(id: copied) {
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copied = false
        }
    }

    private var reportSection: some View {
        let summary = client.diagnosticsReport
        return Section("Сводка для поддержки") {
            DisclosureGroup("Предпросмотр") {
                Text(verbatim: summary).font(.caption.monospaced())
            }
            ShareLink(item: summary) {
                Label("Поделиться сводкой", systemImage: "square.and.arrow.up")
            }
            Button {
                UIPasteboard.general.setItems(
                    [[UTType.utf8PlainText.identifier: summary]],
                    options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)]
                )
                copied = true
            } label: {
                if copied {
                    Label("Скопировано на 2 минуты", systemImage: "checkmark.circle.fill")
                } else {
                    Label("Скопировать сводку", systemImage: "doc.on.doc")
                }
            }
        }
    }

    @ViewBuilder private func logSection(_ title: LocalizedStringKey, entries: [String]) -> some View {
        if !entries.isEmpty {
            Section(title) {
                ForEach(entries.indices.reversed(), id: \.self) { index in
                    Text(verbatim: entries[index])
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .privacySensitive()
                }
            }
        }
    }

    private func refresh() {
        client.refreshTunnelJournal()
        client.poll(diagnostics: true)
    }
}
