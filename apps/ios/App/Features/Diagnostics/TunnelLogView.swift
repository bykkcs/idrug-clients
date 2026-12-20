import NetworkExtension
import SwiftUI
import UIKit

private struct ShareJournal: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct TunnelLogView: View {
    @ObservedObject var client: Client
    @ObservedObject private var log: ClientLog
    @Environment(\.scenePhase) private var phase

    init(client: Client) {
        self.client = client
        self.log = client.log
    }

    private enum Action: Equatable { case export, clear }
    @State private var action: Action?
    @State private var confirmingClear = false
    @State private var sharing = false
    @State private var document: URL?
    @State private var notice: String?

    private struct RefreshKey: Equatable {
        let loaded: Bool
        let status: NEVPNStatus
        let connectedAt: Date?
        let available: Bool
    }

    private var refreshKey: RefreshKey? {
        guard phase == .active else { return nil }
        return RefreshKey(loaded: client.vpnLoaded, status: client.status,
                          connectedAt: client.started, available: client.vpnIssue == nil)
    }

    var body: some View {
        List {
            Section {
                Button { action = .export } label: {
                    if action == .export {
                        HStack {
                            ProgressView()
                            Text("Подготовка журнала…")
                        }
                    } else {
                        Label("Экспортировать и отправить", systemImage: "square.and.arrow.up")
                    }
                }
                .accessibilityIdentifier("journal.export")
                Button(role: .destructive) { confirmingClear = true } label: {
                    Label("Очистить", systemImage: "trash")
                }
                .accessibilityIdentifier("journal.clear")
                .confirmationDialog("Очистить журнал?", isPresented: $confirmingClear, titleVisibility: .visible) {
                    Button("Очистить", role: .destructive) { action = .clear }
                    Button("Отмена", role: .cancel) {}
                } message: {
                    Text("Сохранённые события и снимок последнего обрыва будут удалены.")
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Хранятся последние 24 часа, до 32 МБ. В файл входят технические события без адресов и содержимого запросов.")
                    if client.status != .connected {
                        Text("Без подключения доступен журнал приложения и последняя сводка. История туннеля доступна при работающем VPN.")
                    }
                    if let notice { Text(verbatim: notice).foregroundStyle(.primary) }
                }
            }
            .disabled(action != nil || sharing)
            Section("Состояние VPN") {
                LabeledContent("Статус", value: client.label)
                if let channel = log.ipcChannelName {
                    LabeledContent("Канал диагностики", value: channel)
                }
            }
            .labeledContentStyle(AdaptiveValueStyle())
            memorySection
        }
        .navigationTitle("Журнал VPN")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: refreshKey) {
            guard refreshKey != nil, !Task.isCancelled, action == nil else { return }
            client.poll(diagnostics: true)
            client.refreshTunnelJournal()
        }
        .task(id: action) {
            guard let task = action else { return }
            defer { action = nil }
            notice = nil
            do {
                switch task {
                case .export:
                    let url = try await client.exportJournal()
                    guard !Task.isCancelled else {
                        DiagnosticExport.remove(url)
                        return
                    }
                    document = url
                    sharing = true
                case .clear:
                    let done = try await client.clearJournal()
                    notice = done ? String(localized: "Журнал очищен.")
                        : String(localized: "Журнал приложения очищен. История туннеля удалится при следующей связи с VPN.")
                }
            } catch is CancellationError {
                return
            } catch {
                notice = task == .export ? String(localized: "Не удалось подготовить файл журнала.")
                    : String(localized: "Не удалось полностью очистить журнал.")
            }
        }
        .sheet(isPresented: $sharing, onDismiss: {
            if let document { DiagnosticExport.remove(document) }
            document = nil
        }) {
            if let document { ShareJournal(url: document) }
        }
    }

    private var memorySection: some View {
        Section {
            if let idle = client.idleMemorySummary {
                LabeledContent("В покое без VPN", value: idle)
                    .accessibilityIdentifier("memory.idle")
                if let heap = client.idleAllocatorSummary {
                    LabeledContent("Занято в malloc в покое", value: heap)
                }
            }
            LabeledContent("Приложение", value: log.appMemorySample?.current ?? String(localized: "Нет замера"))
                .accessibilityIdentifier("memory.app")
            if let sample = log.appMemorySample {
                if let peak = sample.peak {
                    LabeledContent("Пик приложения", value: peak)
                }
                LabeledContent("Замер приложения", value: sample.capturedAt.formatted(date: .omitted, time: .standard))
                    .accessibilityIdentifier("memory.app.timestamp")
            }
            if let sample = log.memorySample {
                LabeledContent("Замер VPN", value: sample.capturedAt.formatted(date: .omitted, time: .standard))
                Text(verbatim: sample.details)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("memory.tunnel")
                if let total = sample.pairedTotal {
                    LabeledContent("Вместе с VPN", value: "≈ \(total)")
                }
                if let maximum = sample.pairedMaximum {
                    LabeledContent("Максимум за сеанс", value: "≈ \(maximum)")
                }
            } else {
                LabeledContent("VPN", value: String(localized: "Нет замера"))
            }
        } header: {
            Text("Память")
        } footer: {
            Text("Показаны последние замеры. Память процесса включает системные расходы. malloc учитывает только выделенные блоки. Показания iDroid и симулятора могут отличаться от iPhone.")
        }
        .monospacedDigit()
        .labeledContentStyle(AdaptiveValueStyle())
    }
}
