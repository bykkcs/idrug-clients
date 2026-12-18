import SwiftUI
import UniformTypeIdentifiers

struct TunnelLogView: View {
    @ObservedObject var client: Client
    @ObservedObject private var log: ClientLog

    init(client: Client) {
        self.client = client
        self.log = client.log
    }

    @State private var copied = false
    @State private var confirmingClear = false
    @State private var showDetails = false
    @State private var showReport = false
    @Environment(\.scenePhase) private var phase

    private var empty: Bool {
        log.journal.isEmpty && log.tunnelEvents.isEmpty && !log.hasCrashEvents
    }

    var body: some View {
        List {
            Section {
                if let idle = client.idleMemorySummary {
                    Text(idle).monospacedDigit().accessibilityIdentifier("memory.idle")
                }
                if let sample = log.appMemorySample {
                    Text(sample).monospacedDigit().accessibilityIdentifier("memory.app")
                }
                if let sample = log.memorySample { Text("VPN \(sample)").monospacedDigit() }
                if let channel = log.ipcChannelName {
                    LabeledContent("Канал диагностики", value: channel)
                }
                Toggle(isOn: Binding(
                    get: { log.coreLogVerbose },
                    set: { client.setCoreLogVerbose($0) }
                )) {
                    Label("Подробный журнал", systemImage: "text.magnifyingglass")
                }
            } footer: {
                Text("Подробные события могут содержать адреса и маршруты. Они доступны только при просмотре на устройстве.")
            }

            Section {
                DisclosureGroup("Сводка для поддержки", isExpanded: $showReport) {
                    if showReport { reportContent }
                }
            }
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
                    logSection("Журнал приложения", entries: log.journal)
                    logSection("PacketTunnel и ядро · UTC", entries: log.tunnelEvents)
                    logSection("Последний обрыв", entries: log.lastCrashEvents)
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

    private var reportContent: some View {
        let summary = client.diagnosticsReport
        return Group {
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
            Text(verbatim: summary)
                .font(.caption.monospaced())
                .fixedSize(horizontal: false, vertical: true)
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
